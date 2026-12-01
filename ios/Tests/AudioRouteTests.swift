import AVFoundation
import CryptoKit
import Foundation
import MediaPlayer
import SwiftUI

// Test-host colors for shared output views; the application theme is not part of this runner.
enum Theme {
    static let ink = Color.primary
    static let secondary = Color.secondary
    static let muted = Color.secondary
    static let accent = Color.orange
    static let selected = Color.orange.opacity(0.1)
    static let surface = Color.clear
    static let paper = Color.clear
}

@main
struct AudioRouteTests: App {
    var body: some Scene {
        WindowGroup {
            Color.clear.task {
                do {
                    try await Self.run()
                    fflush(stdout)
                    exit(EXIT_SUCCESS)
                } catch {
                    print("FAIL: \(error)")
                    fflush(stdout)
                    exit(EXIT_FAILURE)
                }
            }
        }
    }

    @MainActor static func run() async throws {
        let media = Bundle.main.url(forResource: "song", withExtension: "mp3")!
        let data = try Data(contentsOf: media)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resona-route-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineStore(root: root)
        let track = Track(
            id: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            title: "Route Test", artist: "Resona", albumArtist: "Resona", album: "Tests",
            year: "2026", number: 1, disc: 1, duration: 60, format: "mp3",
            bitrate: 128000, sampleRate: 44100, artwork: nil, favorite: false
        )
        try store.save(track, temporary: media, cover: nil, lyrics: nil)
        let siblings = try ["song2", "song3"].enumerated().map { index, name -> Track in
            let url = Bundle.main.url(forResource: name, withExtension: "mp3")!
            let bytes = try Data(contentsOf: url)
            let item = Track(
                id: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                title: "Route Test \(index + 2)", artist: "Resona", albumArtist: "Resona", album: "Tests",
                year: "2026", number: index + 2, disc: 1, duration: 60, format: "mp3",
                bitrate: 128000, sampleRate: 44100, artwork: nil, favorite: false
            )
            try store.save(item, temporary: url, cover: nil, lyrics: nil)
            return item
        }
        try await playbackHistoryTests(store: store, queue: [track] + siblings)
        let engine = AVPlayer()
        let player = PlayerModel(downloads: store, cache: PlaybackCache(root: root.appendingPathComponent("cache")), player: engine)
        check(!engine.allowsExternalPlayback,
              "Music player must disable external video playback so AirPlay stays audio-only")
        check(player.nowPlayingSession.players.contains(where: { $0 === engine }),
              "Music player must bind AVPlayer to MPNowPlayingSession for iOS route picker controls")
        let commands = player.nowPlayingSession.remoteCommandCenter
        check(commands.playCommand.isEnabled && commands.pauseCommand.isEnabled &&
              commands.togglePlayPauseCommand.isEnabled && commands.nextTrackCommand.isEnabled &&
              commands.previousTrackCommand.isEnabled && commands.changePlaybackPositionCommand.isEnabled &&
              commands.changePlaybackRateCommand.isEnabled,
              "MPNowPlayingSession remote commands must be enabled for system route controls")
        let session = AVAudioSession.sharedInstance()
        check(session.category == .playback && session.routeSharingPolicy == .default,
              "Startup must use the default route policy without automatic AirPlay suggestions")
        check(!player.nowPlayingSession.isActive,
              "Opening the app without playback must not activate the Now Playing session")
        player.volume = 0
        player.play(track, queue: [track], session: nil)
        for _ in 0..<30 {
            if engine.rate > 0,
               ((player.nowPlayingInfoCenter.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? 0) > 0 {
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        check(engine.rate > 0, player.error ?? "Playback did not start")
        check(session.category == .playback && session.routeSharingPolicy == .default,
              "Playback must preserve manual routing without opting into automatic AirPlay handoff")
        check(player.nowPlayingSession.automaticallyPublishesNowPlayingInfo,
              "Playing audio must automatically publish Now Playing info via MPNowPlayingSession")
        let playingCenter = player.nowPlayingInfoCenter
        let playingInfo = playingCenter.nowPlayingInfo
        check(playingInfo?[MPMediaItemPropertyTitle] as? String == track.title,
              "Now Playing info must include track title while playing")
        check((playingInfo?[MPNowPlayingInfoPropertyMediaType] as? NSNumber)?.uintValue == MPNowPlayingInfoMediaType.audio.rawValue,
              "Now Playing info must identify audio media type while playing")
        check(((playingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? 0) > 0,
              "Now Playing info must report a positive playback rate while playing")
        let picker = FullWidthAirPlayRoutePickerView(frame: CGRect(x: 0, y: 0, width: 320, height: 64))
        picker.fullWidth = true
        var prepared = false
        picker.onPrepare = { prepared = true; player.prepareForAudioRouteSelection() }
        picker.layoutIfNeeded()
        guard let routeButton = picker.subviews.compactMap({ $0 as? UIButton }).first else {
            fatalError("System AirPlay route button was not installed")
        }
        check(routeButton.frame == picker.bounds, "The entire AirPlay row must be tappable")
        for point in [CGPoint(x: 8, y: 32), CGPoint(x: 160, y: 32), CGPoint(x: 312, y: 32)] {
            check(picker.hitTest(point, with: nil) === routeButton, "AirPlay row taps must reach Apple's route control")
        }
        routeButton.sendActions(for: .touchDown)
        check(prepared, "Manual route activation must happen before the system picker opens")
        check(session.category == .playback && session.routeSharingPolicy == .longFormAudio,
              "Only explicit route selection should enable the long-form audio route")
        check(player.nowPlayingSession.automaticallyPublishesNowPlayingInfo,
              "Route selection prep must preserve automatic Now Playing publication while playing")
        check(player.nowPlayingInfoCenter.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == track.title,
              "Route selection prep must preserve track metadata while playing")
        check(PlayerModel.classifyPort(.airPlay) == .airPlay, "AirPlay port must classify as airPlay")
        check(PlayerModel.classifyPort(.bluetoothA2DP) == .bluetooth, "Bluetooth A2DP must classify as bluetooth")
        check(PlayerModel.classifyPort(.bluetoothHFP) == .bluetooth, "Bluetooth HFP must classify as bluetooth")
        check(PlayerModel.classifyPort(.bluetoothLE) == .bluetooth, "Bluetooth LE must classify as bluetooth")
        check(PlayerModel.classifyPort(.builtInSpeaker) == .speaker, "BuiltInSpeaker must classify as speaker")
        check(PlayerModel.swipeDirection(for: CGSize(width: -90, height: 8)) == .next, "Swiping left on the record must advance the queue")
        check(PlayerModel.swipeDirection(for: CGSize(width: 90, height: -8)) == .previous, "Swiping right on the record must go back")
        check(PlayerModel.swipeDirection(for: CGSize(width: -59, height: 0)) == nil, "Short swipes must not change tracks")
        check(PlayerModel.swipeDirection(for: CGSize(width: -70, height: 65)) == nil, "Diagonal drags must not change tracks")
        check(PlayerModel.swipeDirection(for: CGSize(width: 10, height: -120)) == nil, "Vertical scrolling must not change tracks")
        check(!player.activeOutput.name.isEmpty, "Active output name must never be empty")

        for reason in [AVAudioSession.RouteChangeReason.newDeviceAvailable, .routeConfigurationChange] {
            // AVPlayer can pause independently of the user's playback intent during a route transition.
            engine.pause()
            await settle()
            check(!player.playing, "Paused engine must report playing == false")
            await route(reason)
            check(engine.rate > 0 && player.playing, "Active playback did not recover after \(reason)")
        }

        player.pause()
        await settle()
        let pausedCenter = player.nowPlayingInfoCenter
        check(((pausedCenter.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? -1) == 0,
              "Paused audio must report playback rate 0")
        player.prepareForAudioRouteSelection()
        check(session.category == .playback && session.routeSharingPolicy == .longFormAudio,
              "Manual route selection while paused must keep AirPlay audio routing available")
        check(player.nowPlayingInfoCenter.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == track.title,
              "Route selection prep must preserve track metadata while paused")
        check(((player.nowPlayingInfoCenter.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? -1) == 0,
              "Route selection prep must preserve paused rate 0")
        await route(.newDeviceAvailable)
        await route(.routeConfigurationChange)
        check(engine.rate == 0 && !player.playing, "Connecting headphones restarted user-paused audio")

        player.resume()
        await settle()
        await route(.oldDeviceUnavailable)
        check(engine.rate == 0 && !player.playing, "Headphone removal did not pause playback")
        await route(.newDeviceAvailable)
        await route(.routeConfigurationChange)
        check(engine.rate == 0, "Reconnecting headphones restarted disconnected audio")

        player.resume()
        await settle()
        await interruption(.began)
        await route(.oldDeviceUnavailable)
        await route(.newDeviceAvailable)
        await route(.routeConfigurationChange)
        check(engine.rate == 0, "An earbud switch restarted audio before a play command")
        // iOS does not guarantee an interruption-ended notification after a route transition.
        player.toggle()
        await settle()
        check(engine.rate > 0 && player.playing, "Switching earbuds left the play button blocked by a stale interruption")
        await interruption(.ended)
        engine.pause()
        await route(.routeConfigurationChange)
        check(engine.rate > 0, "A late interruption-ended notification discarded manual playback intent")

        player.resume()
        await settle()
        await interruption(.began)
        player.resume(automatically: true)
        await settle()
        check(engine.rate == 0 && !player.playing, "Automatic playback restarted audio during an interruption")
        let interruptedItem = engine.currentItem
        player.mode = .repeatOne
        player.next(automatic: true)
        player.mode = .sequential
        await settle()
        check(engine.currentItem === interruptedItem && engine.rate == 0,
              "Automatic track advancement bypassed an interruption")
        player.setPlaybackRate(1.2)
        await route(.newDeviceAvailable)
        await route(.routeConfigurationChange)
        check(engine.rate == 0, "A route change or rate change resumed audio during an interruption")
        await interruption(.ended, options: [.shouldResume])
        check(engine.rate > 0, "Resumable interruption lost playback intent")

        await interruption(.began)
        await interruption(.ended)
        await route(.newDeviceAvailable)
        check(engine.rate == 0, "A non-resumable interruption restarted audio")

        player.resume()
        await settle()
        await interruption(.began)
        player.pause()
        await interruption(.ended, options: [.shouldResume])
        await route(.newDeviceAvailable)
        check(engine.rate == 0, "Pausing during an interruption lost user intent")

        player.resume()
        await settle()
        player.handleCallStateChanged(active: true)
        await settle()
        check(engine.rate == 0 && !player.playing, "A VoIP call without an interruption did not pause audio")
        player.resume()
        player.prepareForAudioRouteSelection()
        player.setPlaybackRate(1.4)
        await route(.newDeviceAvailable)
        await route(.routeConfigurationChange)
        check(engine.rate == 0 && !player.playing, "A playback command or route change restarted audio during a call")
        player.handleCallStateChanged(active: false)
        await settle()
        check(engine.rate > 0, "Ending a VoIP call lost playback intent")

        player.handleCallStateChanged(active: true)
        await interruption(.began)
        await interruption(.ended, options: [.shouldResume])
        await route(.routeConfigurationChange)
        check(engine.rate == 0, "An interruption ending before hangup restarted audio during a call")
        player.handleCallStateChanged(active: false)
        await settle()
        check(engine.rate > 0, "Hangup did not resume audio after a resumable interruption")

        await interruption(.began)
        player.handleCallStateChanged(active: true)
        player.handleCallStateChanged(active: false)
        await settle()
        check(engine.rate == 0, "Hangup resumed audio before the interruption ended")
        await interruption(.ended, options: [.shouldResume])
        check(engine.rate > 0, "An interruption ending after hangup lost playback intent")

        player.handleCallStateChanged(active: true)
        await interruption(.began)
        await interruption(.ended)
        player.handleCallStateChanged(active: false)
        await settle()
        check(engine.rate > 0 && player.playing, "Hangup did not resume audio after a call interruption without shouldResume")

        await interruption(.began)
        player.handleCallStateChanged(active: true)
        player.handleCallStateChanged(active: false)
        await interruption(.ended)
        check(engine.rate > 0 && player.playing, "Late non-resumable call interruption end after hangup must still resume")

        let defaultFallbackDelay = player.callResumeFallbackDelay
        let defaultRetryDelays = player.autoResumeRetryDelays
        player.callResumeFallbackDelay = 0.35
        player.autoResumeRetryDelays = [0.15, 0.15]
        player.handleCallStateChanged(active: true)
        await interruption(.began)
        player.handleCallStateChanged(active: false)
        await settle()
        check(engine.rate == 0 && !player.playing, "Fallback resume fired before giving interruption(.ended) a brief window")
        await waitFor("Hangup fallback did not resume audio when interruption(.ended) was missing") { engine.rate > 0 && player.playing }

        var otherAudioPlaying = true
        player.isOtherAudioPlayingOverride = { otherAudioPlaying }
        player.autoResumeRetryDelays = [0.25, 0.25, 0.25]
        player.handleCallStateChanged(active: true)
        await interruption(.began)
        player.handleCallStateChanged(active: false)
        try await Task.sleep(nanoseconds: 450_000_000)
        check(engine.rate == 0 && !player.playing, "Fallback resume started while another audio session was still playing")
        otherAudioPlaying = false
        await waitFor("Fallback resume did not recover once other audio stopped") { engine.rate > 0 && player.playing }
        player.isOtherAudioPlayingOverride = nil

        var activationAttempts = 0
        player.activateAudioSessionOverride = {
            activationAttempts += 1
            if activationAttempts <= 2 {
                throw NSError(domain: NSOSStatusErrorDomain, code: 560557684)
            }
        }
        player.autoResumeRetryDelays = [0.15, 0.15, 0.15]
        player.handleCallStateChanged(active: true)
        await interruption(.began)
        await interruption(.ended, options: [.shouldResume])
        player.handleCallStateChanged(active: false)
        await waitFor("Transient audio session activation failures after hangup did not retry and resume") { engine.rate > 0 && player.playing }
        check(activationAttempts == 3 && player.error == nil,
              "Transient post-hangup activation failures should retry quietly without surfacing an error")
        player.activateAudioSessionOverride = nil

        player.handleCallStateChanged(active: true)
        await interruption(.began)
        player.handleCallStateChanged(active: false)
        player.pause()
        try await Task.sleep(nanoseconds: 600_000_000)
        check(engine.rate == 0 && !player.playing, "User pause while post-hangup retry was pending was overridden")

        player.resume()
        await settle()
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: session,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionInterruptionReasonKey: UInt(1) // AVAudioSession.InterruptionReason.appWasSuspended
            ]
        )
        await settle()
        check(engine.rate > 0 && player.playing, "Delayed appWasSuspended interruption paused active playback")

        player.handleCallStateChanged(active: true)
        await interruption(.began)
        await interruption(.ended, options: [.shouldResume])
        player.handleCallStateChanged(active: false)
        await settle()
        check(engine.rate > 0 && player.playing, "Call hangup must resume before testing post-call route recovery")
        engine.pause()
        await route(.categoryChange)
        check(engine.rate > 0 && player.playing, "Post-hangup categoryChange route transition did not recover playback")
        engine.pause()
        await route(.override)
        check(engine.rate > 0 && player.playing, "Post-hangup override route transition did not recover playback")

        player.activateAudioSessionOverride = { throw NSError(domain: NSOSStatusErrorDomain, code: 560557684) }
        player.callResumeFallbackDelay = 0.05
        player.autoResumeRetryDelays = [0.05]
        player.handleCallStateChanged(active: true)
        await interruption(.began)
        player.handleCallStateChanged(active: false)
        try await Task.sleep(nanoseconds: 250_000_000)
        check(engine.rate == 0 && !player.playing, "Playback resumed unexpectedly while session activation was blocked")
        player.activateAudioSessionOverride = nil
        player.handleApplicationDidBecomeActive()
        await settle()
        check(engine.rate > 0 && player.playing, "Returning to foreground did not recover a missed post-call resume")

        player.callResumeFallbackDelay = defaultFallbackDelay
        player.autoResumeRetryDelays = defaultRetryDelays

        check(!PlayerModel.shouldPauseForUnavailableRoute(previousPorts: [.bluetoothA2DP], currentPorts: [.bluetoothHFP]),
              "Bluetooth A2DP to HFP switch must not pause playback intent")
        check(!PlayerModel.shouldPauseForUnavailableRoute(previousPorts: [.bluetoothHFP], currentPorts: [.bluetoothA2DP]),
              "Bluetooth HFP to A2DP switch must not pause playback intent")
        check(!PlayerModel.shouldPauseForUnavailableRoute(previousPorts: [.builtInReceiver], currentPorts: [.builtInSpeaker]),
              "Built-in receiver to speaker switch must not pause playback intent")
        check(PlayerModel.shouldPauseForUnavailableRoute(previousPorts: [.headphones], currentPorts: [.builtInSpeaker]),
              "Unplugging wired headphones must pause playback")
        check(PlayerModel.shouldPauseForUnavailableRoute(previousPorts: [.bluetoothA2DP], currentPorts: [.builtInSpeaker]),
              "Disconnecting Bluetooth headphones must pause playback")
        check(PlayerModel.shouldPauseForUnavailableRoute(previousPorts: [.bluetoothHFP], currentPorts: [.builtInSpeaker]),
              "Disconnecting Bluetooth HFP must pause playback")
        check(PlayerModel.shouldPauseForUnavailableRoute(previousPorts: [], currentPorts: [.builtInSpeaker]),
              "Unknown unavailable previous route must keep conservative pause behavior")

        player.resume()
        await settle()
        player.handleCallStateChanged(active: true)
        player.pause()
        player.handleCallStateChanged(active: false)
        await route(.routeConfigurationChange)
        check(engine.rate == 0, "Hangup restarted user-paused audio")
        player.handleCallStateChanged(active: true)
        player.handleCallStateChanged(active: false)
        await settle()
        check(engine.rate == 0, "A call restarted audio that was already paused")

        player.resume()
        await settle()
        engine.pause()
        await route(.categoryChange)
        await route(.override)
        check(engine.rate == 0, "An unrelated route notification restarted audio")
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: session,
                                        userInfo: [AVAudioSessionRouteChangeReasonKey: UInt.max])
        await settle()
        check(engine.rate == 0, "An unknown route notification restarted audio")
        player.stop()
        await settle()
        check(!player.nowPlayingSession.automaticallyPublishesNowPlayingInfo,
              "Stopped playback must disable automatic Now Playing publication")
        check(player.nowPlayingInfoCenter.nowPlayingInfo == nil,
              "Stopped playback must clear nowPlayingInfo")
        await route(.newDeviceAvailable)
        check(engine.currentItem == nil && !player.playing, "A route notification restarted stopped audio")
        try await directAirPlayTests(store: store, track: track)
        print("PASS: iOS music routing, device recovery, interruptions, VoIP calls and inline direct AirPlay playback")
    }

    @MainActor private final class TestAirPlayBackend: DirectAirPlayBackend {
        var devices: [AudioOutputDevice] = []
        var activeDeviceID: String?
        var connectingDeviceID: String?
        var hasAirPlay2Targets = true
        var lastError: String?
        var onStateChange: (() -> Void)?
        var onDisconnect: ((String?) -> Void)?
        var discoveryStarts = 0
        var refreshes = 0
        var flushes = 0
        var lastVolume: Float?
        var failConnect = false
        var failCapture = false
        var delayedFailureID: String?
        private let port: UInt16
        private let buffer = RAOPPCMBuffer()
        private let tap = RAOPAudioTap()
        private var session: RAOPSession?

        init(port: UInt16) { self.port = port }
        func startDiscovery() { discoveryStarts += 1 }
        func refreshDiscovery() { refreshes += 1 }
        func connect(deviceID: String, initialVolume: Float) async throws {
            if deviceID == delayedFailureID {
                try await Task.sleep(nanoseconds: 300_000_000)
                throw RAOPError.connectionFailed("Delayed test failure")
            }
            if failConnect { throw RAOPError.connectionFailed("Test connection failure") }
            let sender = try RAOPSession(host: "127.0.0.1", port: port, deviceName: "Test Speaker", codecs: [0], encryptionTypes: [0], buffer: buffer)
            try await sender.connect(initialVolume: initialVolume)
            session = sender
            activeDeviceID = deviceID
            onStateChange?()
        }
        func disconnect() {
            session?.disconnect()
            session = nil
            activeDeviceID = nil
            onStateChange?()
        }
        func setVolume(_ volume: Float) { lastVolume = volume; session?.setVolume(volume) }
        func flush() { flushes += 1; session?.flush() }
        func attachTap(to item: AVPlayerItem) async throws {
            if failCapture { throw RAOPError.protocolError("Test capture failure") }
            try await tap.attach(to: item, buffer: buffer)
        }
        func detachTap(from item: AVPlayerItem) { tap.detach(from: item) }
    }

    @MainActor private static func directAirPlayTests(store: OfflineStore, track: Track) async throws {
        let crypto = try RAOPCrypto()
        check(try crypto.encryptedAESKeyBase64().count == 342, "iOS RAOP must support RSA-2048 session key wrapping")
        let encoder = RAOPAudioEncoder(supportedCodecs: [1])
        let samples = [Int16](repeating: 1234, count: RAOPAudioEncoder.framesPerPacket * 2)
        let encoded = encoder.encode(interleavedStereoInt16: samples)
        check(encoder.codec == .alac && encoder.magicCookie?.count == 24 && !encoded.isEmpty && encoded.count < samples.count * 2,
              "iOS RAOP must produce ALAC packets, not mislabeled raw PCM")
        let portURL = Bundle.main.url(forResource: "raop-port", withExtension: "txt")!
        let port = UInt16(try String(contentsOf: portURL, encoding: .utf8))!
        let backend = TestAirPlayBackend(port: port)
        let device = AudioOutputDevice(id: "raop:test-one", name: "Test AirPlay Speaker", kind: .airPlay, isDefault: false)
        let second = AudioOutputDevice(id: "raop:test-two", name: "Second AirPlay Speaker", kind: .airPlay, isDefault: false)
        backend.devices = [device, second]
        let model = PlayerModel(downloads: store, cache: PlaybackCache(root: store.root.appendingPathComponent("airplay-cache")))
        model.volume = 0
        model.configureDirectAirPlay(backend)
        check(backend.discoveryStarts == 0, "Opening the app must not start AirPlay browsing automatically")
        model.refreshDirectAirPlayDevices()
        check(backend.refreshes == 1 && model.directAirPlayOutputs == backend.devices, "Inline AirPlay rows must come from the configured discovery backend")
        model.selectDirectAirPlay(device.id)
        await waitFor { model.directAirPlayID == device.id }
        check(model.airPlayActive && model.activeOutput.id == device.id, "Direct AirPlay must publish the selected output")
        model.play(track, queue: [track], session: nil)
        await waitFor { model.avPlayer.currentItem?.audioMix != nil && model.avPlayer.rate > 0 }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        model.volume = 0.37
        check(model.avPlayer.volume == 0 && backend.lastVolume == 0.37, "Direct volume controls must not unmute local playback")
        model.pause()
        await settle()
        let pausedFlushes = backend.flushes
        check(pausedFlushes > 0 && model.avPlayer.rate == 0, "Pausing direct AirPlay must flush remote audio")
        await route(.oldDeviceUnavailable)
        await route(.newDeviceAvailable)
        check(model.avPlayer.rate == 0, "A route change must not restart user-paused direct AirPlay")
        model.resume()
        await waitFor { model.avPlayer.rate > 0 }
        await interruption(.began)
        check(backend.flushes > pausedFlushes && model.avPlayer.rate == 0, "An interruption must flush direct AirPlay without losing playback intent")
        await interruption(.ended, options: [.shouldResume])
        await waitFor { model.avPlayer.rate > 0 }
        model.seek(2)
        await settle()
        model.handleCallStateChanged(active: true)
        check(model.avPlayer.rate == 0, "A VoIP call must pause the direct AirPlay decoder")
        model.pause()
        model.handleCallStateChanged(active: false)
        check(model.avPlayer.rate == 0, "Hangup must preserve a user pause on direct AirPlay")
        model.volume = 0
        model.disconnectDirectAirPlay()
        check(model.directAirPlayID == nil && model.avPlayer.currentItem?.audioMix == nil, "Disconnecting must detach the capture tap")
        backend.failConnect = true
        model.selectDirectAirPlay(device.id)
        await waitFor { model.directAirPlayConnectingID == nil }
        check(model.directAirPlayID == nil && model.directAirPlayError != nil, "Failed direct connections must not report a selected device")
        backend.failConnect = false
        backend.failCapture = true
        model.selectDirectAirPlay(device.id)
        await waitFor { model.directAirPlayError?.contains("Test capture failure") == true && model.directAirPlayID == nil }
        check(model.avPlayer.rate == 0, "Capture failure must not fall through to audible local playback")
        backend.failCapture = false
        backend.delayedFailureID = device.id
        model.selectDirectAirPlay(device.id)
        try await Task.sleep(nanoseconds: 50_000_000)
        model.selectDirectAirPlay(second.id)
        await waitFor { model.directAirPlayID == second.id }
        try await Task.sleep(nanoseconds: 400_000_000)
        check(model.directAirPlayError == nil && model.avPlayer.volume == 0, "A superseded connection failure must not overwrite or unmute the new route")
        backend.delayedFailureID = nil
        backend.failConnect = true
        model.selectDirectAirPlay(device.id)
        await waitFor { model.directAirPlayConnectingID == nil }
        check(model.directAirPlayID == nil && model.directAirPlayError != nil && model.avPlayer.rate == 0,
              "A failed speaker switch must clear the previous selection and keep local playback paused")
        model.disconnectDirectAirPlay()
        model.stop()
    }

    @MainActor private static func playbackHistoryTests(store: OfflineStore, queue: [Track]) async throws {
        let first = queue[0], second = queue[1], third = queue[2]
        let model = PlayerModel(downloads: store, cache: PlaybackCache(root: store.root.appendingPathComponent("history-cache")))
        model.volume = 0

        model.play(first, queue: queue, session: nil)
        await waitFor { model.current?.id == first.id && model.playing }
        model.play(third, queue: queue, session: nil)
        await waitFor { model.current?.id == third.id && model.playing }
        model.previous()
        await waitFor("Previous must resume the previously played track") { model.current?.id == first.id }
        check(model.playing, "Previous must resume the track that actually played before")

        model.mode = .shuffle
        model.play(first, queue: queue, session: nil)
        await waitFor { model.current?.id == first.id }
        model.next()
        await waitFor { model.current?.id != first.id && model.playing }
        let shuffled = model.current?.id
        model.previous()
        await waitFor("Shuffle previous must return to the played track") { model.current?.id == first.id }
        check(model.current?.id == first.id, "Shuffle previous must not jump to a random or unplayed queue item (was \(shuffled ?? "nil"))")

        model.mode = .sequential
        model.play(second, queue: queue, session: nil)
        await waitFor { model.current?.id == second.id }
        model.seek(10)
        await settle()
        model.previous()
        await settle()
        check(model.current?.id == second.id && model.position < 3, "Previous after three seconds must restart the current track")

        let fresh = PlayerModel(downloads: store, cache: PlaybackCache(root: store.root.appendingPathComponent("history-cache-2")))
        fresh.volume = 0
        fresh.play(third, queue: queue, session: nil)
        await waitFor { fresh.current?.id == third.id }
        fresh.previous()
        await waitFor("Fallback previous without history") { fresh.current?.id == second.id }
        check(fresh.current?.id == second.id, "Without playback history previous must fall back to the queue order")

        fresh.stop()
        model.stop()
    }

    @MainActor private static func waitFor(_ message: String = "Timed out waiting for direct AirPlay playback",
                                           _ condition: () -> Bool) async {
        for _ in 0..<50 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        check(condition(), message)
    }

    static func check(_ condition: Bool, _ message: String) {
        guard condition else {
            print("FAIL: \(message)")
            fflush(stdout)
            exit(EXIT_FAILURE)
        }
    }

    @MainActor static func route(_ reason: AVAudioSession.RouteChangeReason) async {
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                                        userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
        await settle()
    }

    @MainActor static func interruption(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions = []) async {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                                        userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue,
                                                   AVAudioSessionInterruptionOptionKey: options.rawValue])
        await settle()
    }

    static func settle() async {
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
}
