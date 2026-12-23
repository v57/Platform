// swift-tools-version: 6.2
import PackageDescription

// Apple frameworks the apps need, reimplemented behind one API per feature: each library uses the Apple framework on
// Apple platforms and the platform's own on Linux, Windows and Android, so apps import these instead of the framework
// (the v57 rule: apps import only SwiftUI and our kits). One library per feature, `Platform<Feature>`, imported on its
// own; `PlatformKit` only says which platform a build runs on and re-exports none of them.

let library: [SwiftSetting] = [.swiftLanguageMode(.v6)]

var targets: [Target] = [
  // What the device is: its platform, for the few decisions apps can't leave to a library.
  .target(name: "PlatformKit", swiftSettings: library),
  .testTarget(name: "PlatformKitTests", dependencies: ["PlatformKit"], swiftSettings: library),
]
var products: [Product] = [.library(name: "PlatformKit", targets: ["PlatformKit"])]

// Power: the internal battery and sleep assertions (IOKit on macOS, UIDevice/UIApplication on iOS, sysfs and logind's
// systemd-inhibit on Linux).
targets += [
  .target(name: "PlatformPower", swiftSettings: library),
  .testTarget(name: "PlatformPowerTests", dependencies: ["PlatformPower"], swiftSettings: library),
]
products += [.library(name: "PlatformPower", targets: ["PlatformPower"])]

// System: the device's name, model, CPU load, memory, storage and network kind (Mach, sysctl and Network.framework
// on Apple platforms, /proc and /sys on Linux).
targets += [
  .target(name: "PlatformSystem", swiftSettings: library),
  .testTarget(name: "PlatformSystemTests", dependencies: ["PlatformSystem"], swiftSettings: library),
]
products += [.library(name: "PlatformSystem", targets: ["PlatformSystem"])]

// Media: a player engine (open, transport, rate, volume, audio and subtitle tracks, time and end events) and its
// SwiftUI video view, on AVFoundation on Apple platforms, GStreamer (playbin) on Linux and Media Foundation on
// Windows; Now Playing (the media keys and the system's media controls) on MediaPlayer, MPRIS over D-Bus on Linux or a
// MediaSession on Android; and conversions of videos and sounds (MediaCodec, Android only).
targets += [
  .target(name: "CAndroidMedia", linkerSettings: ["mediandk", "nativewindow"].map { .linkedLibrary($0, .when(platforms: [.android])) }),
  .target(
    name: "PlatformMedia", dependencies: [.target(name: "CAndroidMedia", condition: .when(platforms: [.android]))],
    swiftSettings: library),
  .testTarget(name: "PlatformMediaTests", dependencies: ["PlatformMedia"], swiftSettings: library),
]
products += [.library(name: "PlatformMedia", targets: ["PlatformMedia"])]

// Disk usage: du-style walks that count hard links and APFS clones once (fts and getattrlist on the Mac, glibc's fts
// through CFTS on Linux), and identical files made into clones of one copy (APFS only).
targets += [
  .target(name: "CFTS"),
  .target(
    name: "PlatformDiskUsage", dependencies: [.target(name: "CFTS", condition: .when(platforms: [.linux, .android]))],
    swiftSettings: library),
  .testTarget(name: "PlatformDiskUsageTests", dependencies: ["PlatformDiskUsage"], swiftSettings: library),
]
products += [.library(name: "PlatformDiskUsage", targets: ["PlatformDiskUsage"])]

// Language model: the system's on-device model (Foundation Models on Apple platforms; none on Linux yet, which says so).
targets += [.target(name: "PlatformLanguageModel", swiftSettings: library)]
products += [.library(name: "PlatformLanguageModel", targets: ["PlatformLanguageModel"])]

// Images: an image file's pixel size and its picture scaled down as RGBA (ImageIO on Apple platforms, GdkPixbuf on
// Linux, the NDK's AImageDecoder on Android), and pictures made into other formats (Android only: apps have ImageIO).
targets += [
  .target(name: "CAndroidImage"),
  .target(
    name: "PlatformImage", dependencies: [.target(name: "CAndroidImage", condition: .when(platforms: [.android]))],
    swiftSettings: library),
  .testTarget(name: "PlatformImageTests", dependencies: ["PlatformImage"], swiftSettings: library),
]
products += [.library(name: "PlatformImage", targets: ["PlatformImage"])]

// Speech: a text read aloud into a sound file, and the language a text is in (Android's TextToSpeech and TextClassifier;
// not on the other platforms yet, which say so).
targets += [.target(name: "PlatformSpeech", swiftSettings: library)]
products += [.library(name: "PlatformSpeech", targets: ["PlatformSpeech"])]

// VPN: the device's tunnel for an app that makes a private network of its own (Android's VpnService; not on the others,
// which run tunnels in an extension or a service).
targets += [.target(name: "PlatformVPN", swiftSettings: library)]
products += [.library(name: "PlatformVPN", targets: ["PlatformVPN"])]

// Broadcast: named messages of a few strings between one user's processes (DistributedNotificationCenter on the Mac,
// Unix datagram sockets in $XDG_RUNTIME_DIR on Linux).
targets += [
  .target(name: "PlatformBroadcast", swiftSettings: library),
  .testTarget(name: "PlatformBroadcastTests", dependencies: ["PlatformBroadcast"], swiftSettings: library),
]
products += [.library(name: "PlatformBroadcast", targets: ["PlatformBroadcast"])]

// HTTP: a response body as it arrives, byte by byte or line by line (URLSession's bytes(for:) on Apple platforms, a
// data delegate on swift-corelibs-foundation).
targets += [
  .target(name: "PlatformHTTP", swiftSettings: library),
  .testTarget(name: "PlatformHTTPTests", dependencies: ["PlatformHTTP"], swiftSettings: library),
]
products += [.library(name: "PlatformHTTP", targets: ["PlatformHTTP"])]

// Web: a web page (load, history, title and loading state, JavaScript, navigation decisions) and its SwiftUI view, on
// WKWebView on Apple platforms and WebKitGTK on Linux.
targets += [
  .target(name: "PlatformWeb", swiftSettings: library),
  .testTarget(name: "PlatformWebTests", dependencies: ["PlatformWeb"], swiftSettings: library),
]
products += [.library(name: "PlatformWeb", targets: ["PlatformWeb"])]

// Discovery: browsing and advertising DNS-SD (Bonjour) services on the local network (dns_sd on Apple platforms, the
// avahi-daemon through libavahi-client on Linux; browsing only through NsdManager on Android).
targets += [
  .target(name: "PlatformDiscovery", swiftSettings: library),
  .testTarget(name: "PlatformDiscoveryTests", dependencies: ["PlatformDiscovery"], swiftSettings: library),
]
products += [.library(name: "PlatformDiscovery", targets: ["PlatformDiscovery"])]

// Camera: capture from a camera (AVCaptureSession), H.264 encoding (VideoToolbox), fragmented MP4 (AVAssetWriter's HLS
// profile), a live H.264 view (AVSampleBufferDisplayLayer), motion detection by frame differencing, and `CameraFeed`, what
// a running camera offers to a HomeKit accessory server. On Android the NDK's camera and MediaCodec, and an MP4 writer of
// its own; no capture or encoding on Linux yet (it says so).
targets += [
  .target(name: "CAndroidCamera", linkerSettings: ["camera2ndk", "mediandk", "nativewindow"].map { .linkedLibrary($0, .when(platforms: [.android])) }),
  .target(
    name: "PlatformCamera", dependencies: [.target(name: "CAndroidCamera", condition: .when(platforms: [.android]))],
    swiftSettings: library),
  .testTarget(name: "PlatformCameraTests", dependencies: ["PlatformCamera"], swiftSettings: library),
]
products += [.library(name: "PlatformCamera", targets: ["PlatformCamera"])]

// Scanning: pages read on the device (text, a page's corners, the page straightened and cleaned up) on Vision and Core
// Image, an imported PDF's pages and text on PDFKit, a copy to give out with parts blacked out and a watermark burned in,
// and the document camera (VisionKit, iPhone and iPad); none of it on Linux yet (each says so).
targets += [
  .target(name: "PlatformScan", swiftSettings: library),
  .testTarget(name: "PlatformScanTests", dependencies: ["PlatformScan"], swiftSettings: library),
]
products += [.library(name: "PlatformScan", targets: ["PlatformScan"])]

// Notifications: ones the device shows by itself, with no push service (UserNotifications on Apple platforms; none on
// Linux yet, which says so), and the one the user opened.
targets += [.target(name: "PlatformNotifications", swiftSettings: library)]
products += [.library(name: "PlatformNotifications", targets: ["PlatformNotifications"])]

// Languages: translations downloaded on request from v57/Localizations, every line checked, and answered in front of
// the app's own strings (an NSBundle subclass on Apple platforms, v57/SwiftUI's text lookup elsewhere); and English
// plural variants behind them (`English`, written by v57/Localizations' Scripts/build).
targets += [
  .target(name: "PlatformLanguages", resources: [.copy("English")], swiftSettings: library),
  .testTarget(name: "PlatformLanguagesTests", dependencies: ["PlatformLanguages"], swiftSettings: library),
]
products += [.library(name: "PlatformLanguages", targets: ["PlatformLanguages"])]

let package = Package(
  name: "Platform",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: products,
  targets: targets
)

#if os(Linux) || os(Windows) || V57_ANDROID
// Off Apple platforms SwiftUI (PlatformMedia's video view, PlatformLanguages' text lookup) is v57/SwiftUI: GitHub's main branch, or the checkout next
// to this one with `V57_LOCAL=1`.
package.dependencies.append(
  Context.environment["V57_LOCAL"] == nil
    ? .package(url: "https://github.com/v57/SwiftUI.git", branch: "main") : .package(path: "../SwiftUI"))
for target in package.targets where ["PlatformMedia", "PlatformWeb", "PlatformCamera", "PlatformScan", "PlatformLanguages"].contains(target.name) {
  target.dependencies.append(.product(name: "SwiftUI", package: "SwiftUI"))
}
// PlatformLanguages checks downloaded files' SHA-256 with CryptoKit: v57/SwiftUI's stand-in (swift-crypto).
for target in package.targets where target.name == "PlatformLanguages" {
  target.dependencies.append(.product(name: "CryptoKit", package: "SwiftUI"))
}
#endif
#if V57_ANDROID
// PlatformSystem reads the device's name and Android version, PlatformPower keeps the screen on and PlatformDiscovery
// browses through SwiftUIPortability's AndroidDevice; the others call Android's services through its AndroidServices.
for target in package.targets
where [
  "PlatformSystem", "PlatformPower", "PlatformDiscovery", "PlatformNotifications", "PlatformScan", "PlatformMedia", "PlatformCamera",
  "PlatformImage", "PlatformSpeech", "PlatformVPN",
]
  .contains(target.name) {
  target.dependencies.append(.product(name: "SwiftUIPortability", package: "SwiftUI"))
}
#endif
#if os(Windows)
// Media Foundation's Media Engine for PlatformMedia (C++ over COM, frames through Direct3D 11): part of Windows, the
// Windows SDK has its headers and libraries.
package.targets.append(
  .target(
    name: "CMediaFoundation",
    linkerSettings: ["mfplat", "mfuuid", "d3d11", "dxgi", "ole32", "oleaut32", "propsys"].map { .linkedLibrary($0) }))
for target in package.targets where target.name == "PlatformMedia" {
  target.dependencies.append("CMediaFoundation")
}
package.cxxLanguageStandard = .cxx17
#endif
#if os(Linux)
// GStreamer for PlatformMedia (`apt install libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev`, plus
// gstreamer1.0-plugins-good/-bad and gstreamer1.0-libav for the codecs at run time). Declared only here: elsewhere
// SwiftPM would look for it with pkg-config.
package.targets.append(
  .systemLibrary(
    name: "CGStreamer", pkgConfig: "gstreamer-video-1.0",
    providers: [.apt(["libgstreamer1.0-dev", "libgstreamer-plugins-base1.0-dev"])]))
// GIO's D-Bus for NowPlaying's MPRIS server (`apt install libglib2.0-dev`, which GTK's headers bring along).
package.targets.append(.systemLibrary(name: "CGio", pkgConfig: "gio-2.0", providers: [.apt(["libglib2.0-dev"])]))
for target in package.targets where target.name == "PlatformMedia" {
  target.dependencies += ["CGStreamer", "CGio"]
}
// GdkPixbuf for PlatformImage (`apt install libgdk-pixbuf-2.0-dev`; GTK desktops have its run-time library).
package.targets.append(
  .systemLibrary(name: "CGdkPixbuf", pkgConfig: "gdk-pixbuf-2.0", providers: [.apt(["libgdk-pixbuf-2.0-dev"])]))
for target in package.targets where target.name == "PlatformImage" {
  target.dependencies.append("CGdkPixbuf")
}
// WebKitGTK for PlatformWeb (`apt install libwebkit2gtk-4.1-dev`; libwebkit2gtk-4.1-0 at run time).
package.targets.append(
  .systemLibrary(name: "CWebKitGtk", pkgConfig: "webkit2gtk-4.1", providers: [.apt(["libwebkit2gtk-4.1-dev"])]))
for target in package.targets where target.name == "PlatformWeb" {
  target.dependencies.append("CWebKitGtk")
}
// Avahi for PlatformDiscovery (`apt install libavahi-client-dev`; desktops run avahi-daemon, without which nothing is
// found or advertised).
package.targets.append(
  .systemLibrary(name: "CAvahi", pkgConfig: "avahi-client", providers: [.apt(["libavahi-client-dev"])]))
for target in package.targets where target.name == "PlatformDiscovery" {
  target.dependencies.append("CAvahi")
}
#endif
