import Foundation
import Testing

@testable import PlatformMedia

@MainActor struct PlatformPlayerTests {
  /// Android's player lives on an app's Java side, which a test run from the shell doesn't have.
  nonisolated static var hasPlayer: Bool {
    #if os(Android)
      false
    #else
      true
    #endif
  }

  @Test func startsIdle() {
    let player = PlatformPlayer()
    #expect(player.state == .idle)
    #expect(player.position == 0)
    #expect(player.tracks.isEmpty)
    #expect(!PlatformPlayer.engineName.isEmpty)
  }

  @Test(.enabled(if: Self.hasPlayer)) func failsOnAMissingFile() async {
    let player = PlatformPlayer()
    let url = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).mp4")
    await #expect(throws: (any Error).self) { try await player.open(url) }
    #expect(player.state == .failed)
  }

  /// Plays `PLATFORM_MEDIA_TEST_FILE` for a moment: it opens with a length and a video track, and the position
  /// moves while playing.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_MEDIA_TEST_FILE"] != nil))
  func playsAFile() async throws {
    let path = ProcessInfo.processInfo.environment["PLATFORM_MEDIA_TEST_FILE"]!
    let player = PlatformPlayer()
    player.isMuted = true
    try await player.open(URL(fileURLWithPath: path))
    #expect(player.state == .ready)
    #expect(player.duration > 0)
    #expect(!player.videoTracks.isEmpty)
    player.play()
    try await Task.sleep(for: .seconds(1.5))
    #expect(player.position > 0.5)
    player.seek(to: player.duration / 2, exact: true)
    player.pause()
    try await Task.sleep(for: .seconds(1))
    #expect(abs(player.position - player.duration / 2) < 1)
    player.stop()
    #expect(player.state == .idle)
  }

  /// `PLATFORM_MEDIA_MULTIAUDIO_FILE` (two audio tracks): the second track stays selected while it plays, whatever
  /// the engine reports while switching.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_MEDIA_MULTIAUDIO_FILE"] != nil))
  func switchesTheAudioTrack() async throws {
    let path = ProcessInfo.processInfo.environment["PLATFORM_MEDIA_MULTIAUDIO_FILE"]!
    let player = PlatformPlayer()
    player.isMuted = true
    try await player.open(URL(fileURLWithPath: path))
    #expect(player.audioTracks.count == 2)
    #expect(player.audioTrackID == 0)
    player.play()
    player.selectAudioTrack(1)
    try await Task.sleep(for: .seconds(1.5))
    #expect(player.audioTrackID == 1)
    #expect(player.state == .playing)
    #expect(player.position > 0.5)
    player.stop()
  }

  /// After the end, a seek stays paused where it lands (the engine doesn't play on).
  @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_MEDIA_MULTIAUDIO_FILE"] != nil))
  func staysPausedAfterSeekingFromTheEnd() async throws {
    let path = ProcessInfo.processInfo.environment["PLATFORM_MEDIA_MULTIAUDIO_FILE"]!
    let player = PlatformPlayer()
    player.isMuted = true
    try await player.open(URL(fileURLWithPath: path))
    player.seek(to: player.duration - 0.5, exact: true)
    player.play()
    try await Task.sleep(for: .seconds(2))
    #expect(player.state == .ended)
    player.seek(to: 2, exact: true)
    try await Task.sleep(for: .seconds(1.5))
    #expect(player.state == .paused)
    #expect(abs(player.position - 2) < 0.3)
    player.stop()
  }
}
