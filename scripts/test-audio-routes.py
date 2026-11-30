#!/usr/bin/env python3
"""Exercise iOS audio routing notifications on an available iPhone simulator."""
import json
import platform
import plistlib
import subprocess
import tempfile
from pathlib import Path
from version import ROOT
from raop_fixture import RAOPFixture

BOOT_TIMEOUT = 240
INSTALL_TIMEOUT = 240
LAUNCH_TIMEOUT = 240
PASS_MARKER = "PASS: iOS music routing,"


def _decode_output(output):
    if output is None:
        return ""
    if isinstance(output, bytes):
        return output.decode("utf-8", errors="replace")
    return output


def launch_and_verify(udid, bundle, *, attempts=2, timeout=LAUNCH_TIMEOUT):
    """Launch the test runner on the simulator, retrying once on a cold-launch stall."""
    for attempt in range(attempts):
        try:
            result = subprocess.run(
                ["xcrun", "simctl", "launch", "--console", "--terminate-running-process", udid, bundle],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout,
            )
        except subprocess.TimeoutExpired as exc:
            partial = _decode_output(exc.stdout if exc.stdout is not None else exc.output)
            if partial:
                print(partial, end="", flush=True)
            subprocess.run(["xcrun", "simctl", "terminate", udid, bundle], capture_output=True)
            if attempt + 1 < attempts:
                print(f"iOS audio-route launch timed out after {timeout}s "
                      f"(attempt {attempt + 1}/{attempts}); retrying...", flush=True)
                continue
            raise SystemExit(f"iOS audio-route tests timed out after {attempts} attempts ({timeout}s each)")
        print(result.stdout, end="", flush=True)
        if result.returncode == 0 and PASS_MARKER in result.stdout:
            return
        if "FAIL:" not in result.stdout and attempt + 1 < attempts:
            subprocess.run(["xcrun", "simctl", "terminate", udid, bundle], capture_output=True)
            print(f"iOS audio-route launch exited prematurely without assertion output "
                  f"(attempt {attempt + 1}/{attempts}); retrying...", flush=True)
            continue
        raise SystemExit("iOS audio-route tests did not complete successfully")


def main():
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
    simulators = [device for runtime, entries in devices["devices"].items() if ".iOS-" in runtime
                  for device in entries if device["name"].startswith("iPhone")]
    if not simulators:
        raise SystemExit("Install an iOS runtime and create an iPhone simulator before running this test")
    simulator = next((device for device in simulators if device["state"] == "Booted"), simulators[0])
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    with tempfile.TemporaryDirectory(prefix="resona-audio-routes-") as tmp:
        folder = Path(tmp)
        app = folder / "ResonaAudioRouteTests.app"
        app.mkdir()
        bundle = "app.resona.audio-route-tests"
        (app / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": bundle,
            "CFBundleExecutable": "ResonaAudioRouteTests",
            "CFBundleName": "ResonaAudioRouteTests",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
            "MinimumOSVersion": "17.0",
            "LSRequiresIPhoneOS": True,
            "UIDeviceFamily": [1],
            "UIBackgroundModes": ["audio"],
            "NSLocalNetworkUsageDescription": "Test local speaker discovery.",
            "NSBonjourServices": ["_http._tcp", "_raop._tcp", "_airplay._tcp"],
            "UILaunchScreen": {},
            "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
        }))
        for name, frequency in (("song", 440), ("song2", 523), ("song3", 659)):
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=frequency={frequency}:sample_rate=44100",
                            "-t", "60", "-ac", "2", "-c:a", "libmp3lame", str(app / f"{name}.mp3")], check=True)
        sources = [ROOT / "ios/Resona" / name for name in ("API.swift", "Lyrics.swift", "Offline.swift", "Player.swift", "DLNA.swift", "DLNAMediaRelay.swift", "DLNAOutputPicker.swift", "RAOPOutput.swift")]
        executable = app / "ResonaAudioRouteTests"
        subprocess.run(["xcrun", "--sdk", "iphonesimulator", "swiftc", "-swift-version", "5", "-sdk", sdk,
                        "-target", f"{platform.machine()}-apple-ios17.0-simulator", *map(str, sources),
                        str(ROOT / "ios/Tests/AudioRouteTests.swift"), "-o", str(executable)], check=True)
        receiver = RAOPFixture()
        (app / "raop-port.txt").write_text(str(receiver.port))
        boot = simulator["state"] != "Booted"
        try:
            subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
            if boot:
                subprocess.run(["xcrun", "simctl", "boot", simulator["udid"]], check=True)
            subprocess.run(["xcrun", "simctl", "bootstatus", simulator["udid"], "-b"], check=True, timeout=BOOT_TIMEOUT)
            # Audio services need the UIKit application lifecycle on hosted simulators.
            subprocess.run(["xcrun", "simctl", "install", simulator["udid"], str(app)], check=True, timeout=INSTALL_TIMEOUT)
            launch_and_verify(simulator["udid"], bundle)
            receiver.verify()
        finally:
            receiver.close()
            subprocess.run(["xcrun", "simctl", "uninstall", simulator["udid"], bundle], capture_output=True)
            if boot:
                subprocess.run(["xcrun", "simctl", "shutdown", simulator["udid"]], check=True)


if __name__ == "__main__":
    main()
