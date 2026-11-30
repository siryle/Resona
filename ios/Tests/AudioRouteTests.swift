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
        await route(.newDeviceAvailable)
        check(engine.rate == 0, "Hangup restarted audio after a non-resumable interruption")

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
        print("PASS: iOS music routing, earbud-switch playback recovery, device connection/configuration recovery, disconnect pause, user pause, interruptions, VoIP calls and stopped playback")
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
