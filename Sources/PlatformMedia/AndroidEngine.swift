#if os(Android)
  import CoreGraphics
  import Foundation
  import Observation
  import SwiftUI

  typealias Engine = AndroidEngine

  /// What `PlatformVideoView` shows on Android: the player's view at the picture's proportions, and the subtitle.
  @MainActor @Observable final class PlatformVideoOutput {
    var aspect: CGFloat = 16 / 9
    var subtitle = ""
  }

  /// Android's own player (`android.media.MediaPlayer`, through SwiftUI's `AndroidMediaPlayer`) behind
  /// `PlatformPlayer`: the device's decoders, drawing straight into the player's view. It names an MP4's timed text as
  /// subtitles and none of a Matroska file's, which `MatroskaText` reads; `PlatformVideoView` draws the lines.
  @MainActor final class AndroidEngine: PlayerEngine {
    static var name: String { "Android MediaPlayer" }
    static var version: String { "Android \(AndroidDevice.systemVersion)" }

    var report: (@MainActor (PlatformPlayer.EngineEvent) -> Void)?
    let player = AndroidMediaPlayer()
    let output = PlatformVideoOutput()
    /// The open file's Matroska side: read beside the player's opening.
    private var matroska: Task<MatroskaText?, Never>?
    /// The subtitle tracks the player itself reads: `matroska`'s ids come after them.
    private var systemSubtitles = 0
    private var matroskaTracks: [MatroskaText.Track] = []
    private var lines: [MatroskaText.Line] = []
    private var reading: Task<Void, Never>?

    init() {
      player.onEvent = { [weak self] event in self?.handle(event) }
    }

    var position: Double { player.position }

    func open(_ url: URL, volume: Double, muted: Bool, rate: Double) {
      reset()
      matroska = Task.detached { url.isFileURL ? try? MatroskaText(path: url.path) : nil }
      setVolume(volume, muted: muted)
      player.setRate(rate)
      player.open(url)
    }

    func play(rate: Double) { player.play(rate: rate) }
    func pause() { player.pause() }
    func seek(to seconds: Double, exact: Bool, rate: Double) { player.seek(to: seconds, exactly: exact) }

    func stop() {
      player.close()
      reset()
    }

    private func reset() {
      matroska?.cancel()
      matroska = nil
      systemSubtitles = 0
      matroskaTracks = []
      showLines(of: nil)
    }

    func setVolume(_ volume: Double, muted: Bool) { player.setVolume(muted ? 0 : volume) }
    func setRate(_ rate: Double, playing: Bool) { player.setRate(rate) }
    func selectAudio(_ id: Int) { player.selectAudio(id) }

    func selectSubtitle(_ id: Int?) {
      guard let id, id >= systemSubtitles, matroskaTracks.indices.contains(id - systemSubtitles) else {
        showLines(of: nil)
        player.selectSubtitle(id)
        return
      }
      player.selectSubtitle(nil)
      showLines(of: matroskaTracks[id - systemSubtitles].number)
    }

    /// Reads a Matroska track's lines off the main thread, then shows them as the video plays.
    private func showLines(of number: Int?) {
      reading?.cancel()
      reading = nil
      lines = []
      output.subtitle = ""
      guard let number, let matroska else { return }
      reading = Task { [weak self] in
        let read = Task.detached { try? await matroska.value?.lines(of: [number])[number] }
        let lines = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
        guard !Task.isCancelled, let self, let lines else { return }
        self.lines = lines
        poll()
      }
    }

    func poll() {
      guard !lines.isEmpty else { return }
      let text = MatroskaText.text(at: player.position, in: lines)
      if text != output.subtitle { output.subtitle = text }
    }

    private func handle(_ event: AndroidMediaPlayer.Event) {
      switch event {
      case .ready(let duration, let found):
        let matroska = matroska
        Task { [weak self] in
          let file = await matroska?.value
          guard let self, self.matroska == matroska else { return }
          ready(duration: duration, found: found, file: file)
        }
      case .videoSize(let size):
        guard size.width > 0, size.height > 0 else { return }
        output.aspect = size.width / size.height
        report?(.videoSize(size))
      case .seeked:
        poll()
        report?(.seeked)
      case .ended: report?(.ended)
      case .failed(let message): report?(.failed(message))
      case .interrupted: report?(.interrupted)
      case .text(let text): output.subtitle = text
      }
    }

    /// The usual name of a codec Android knows by its MIME subtype.
    private static func name(of codec: String) -> String {
      let names = [
        "avc": "h264", "mp4a-latm": "aac", "eac3-joc": "eac3", "vnd.dts": "dts", "vnd.dts.hd": "dts-hd", "mpeg": "mp3",
        "x-vnd.on2.vp8": "vp8", "x-vnd.on2.vp9": "vp9", "av01": "av1", "mp4v-es": "mpeg4",
      ]
      return names[codec] ?? codec
    }

    private func ready(duration: Double, found: [AndroidMediaPlayer.Track], file: MatroskaText?) {
      var counts: [PlatformMediaTrack.Kind: Int] = [:]
      var selected: [PlatformMediaTrack.Kind: Int] = [:]
      var tracks = found.compactMap { track -> PlatformMediaTrack? in
        guard let kind = PlatformMediaTrack.Kind(rawValue: track.kind) else { return nil }
        let id = counts[kind, default: 0]
        counts[kind] = id + 1
        if track.isSelected { selected[kind] = id }
        let title = kind == .audio && file?.audioTitles.indices.contains(id) == true ? file?.audioTitles[id] : nil
        return PlatformMediaTrack(
          id: id, kind: kind, codec: track.codec.map(Self.name(of:)), language: track.language, title: title, channelCount: track.channelCount,
          sampleRate: track.sampleRate, isDefault: track.isSelected)
      }
      systemSubtitles = counts[.subtitle, default: 0]
      // A system that reads them itself has them already.
      matroskaTracks = systemSubtitles == 0 ? file?.tracks ?? [] : []
      tracks += matroskaTracks.enumerated().map { index, track in
        PlatformMediaTrack(
          id: systemSubtitles + index, kind: .subtitle, codec: track.codec, language: track.language, title: track.title,
          isDefault: track.isDefault)
      }
      report?(.ready(duration: duration, tracks: tracks, audio: selected[.audio], subtitle: selected[.subtitle]))
    }
  }
#endif
