#if os(Windows)
  import CMediaFoundation
  import CoreGraphics
  import Foundation

  typealias Engine = MediaFoundationEngine

  /// Media Foundation behind `PlatformPlayer`: the Media Engine (IMFMediaEngine, as Windows' own players use) in
  /// frame-server mode, whose frames reach `PlatformVideoView` as images through the engine's frame thread (pm_mf.cpp),
  /// and whose audio goes to the default device. Track ids are each kind's streams in order. Events arrive on Media
  /// Foundation's threads and are handled on the main queue.
  ///
  /// Plays what Windows has decoders for: MP4, MKV, MOV, AVI, MP3, FLAC… with H.264, AAC, MP3, FLAC and more built
  /// in; HEVC, VP9 and AV1 need Microsoft's codec extensions (Store). Subtitle streams aren't shown yet.
  @MainActor final class MediaFoundationEngine: PlayerEngine {
    static var name: String { "Media Foundation" }
    static var version: String { "Media Foundation (\(ProcessInfo.processInfo.operatingSystemVersionString))" }

    var report: (@MainActor (PlatformPlayer.EngineEvent) -> Void)?
    let output = PlatformVideoOutput()
    private let frames: FrameContext
    private var player: OpaquePointer?
    private var events: EventContext?
    private var isLoaded = false
    private var isSeeking = false
    private var lastMedia: (Double, [PlatformMediaTrack], Int?)?
    /// The audio track ids, mapped to the engine's stream indexes.
    private var audioStreams: [Int32] = []
    /// The audio track the reader picked: the engine reports the old selection until the switch has applied.
    private var chosenAudio: Int?

    init() {
      frames = FrameContext()
      frames.receiver.output = output
    }

    var position: Double {
      guard let player else { return 0 }
      return pm_mf_position(player)
    }

    func open(_ url: URL, volume: Double, muted: Bool, rate: Double) {
      stop()
      let events = EventContext(engine: self, frames: frames)
      var result: Int32 = 0
      guard
        let player = pm_mf_create(
          eventCallback, frameCallback, Unmanaged.passUnretained(events).toOpaque(), &result)
      else {
        report?(.failed("Media Foundation could not start (\(Self.describe(result)))."))
        return
      }
      self.events = events
      self.player = player
      pm_mf_set_volume(player, volume, muted ? 1 : 0)
      pm_mf_set_rate(player, rate)
      let address = url.isFileURL ? url.absoluteURL.absoluteString : url.absoluteString
      let status = address.withCString(encodedAs: UTF16.self) { pm_mf_open(player, $0) }
      if status < 0 { report?(.failed(Self.message(for: status))) }
    }

    func play(rate: Double) {
      guard let player else { return }
      pm_mf_set_rate(player, rate)
      pm_mf_play(player)
    }

    func pause() {
      guard let player else { return }
      pm_mf_pause(player)
    }

    func seek(to seconds: Double, exact: Bool, rate: Double) {
      guard let player else { return }
      isSeeking = true
      pm_mf_seek(player, seconds, exact ? 1 : 0)
    }

    func stop() {
      if let player {
        // No callback runs after this returns; events already queued for the main queue are dropped (`events` is
        // replaced, and each event checks it's still the current one).
        pm_mf_destroy(player)
      }
      player = nil
      events = nil
      isLoaded = false
      isSeeking = false
      lastMedia = nil
      audioStreams = []
      chosenAudio = nil
      frames.receiver.reset()
      output.frame = nil
    }

    func setVolume(_ volume: Double, muted: Bool) {
      guard let player else { return }
      pm_mf_set_volume(player, volume, muted ? 1 : 0)
    }

    func setRate(_ rate: Double, playing: Bool) {
      guard let player else { return }
      pm_mf_set_rate(player, rate)
    }

    func selectAudio(_ id: Int) {
      guard let player, audioStreams.indices.contains(id) else { return }
      chosenAudio = id
      for (index, stream) in audioStreams.enumerated() { pm_mf_select_stream(player, stream, index == id ? 1 : 0) }
      pm_mf_apply_streams(player)
    }

    func selectSubtitle(_ id: Int?) {}

    func poll() {}

    // MARK: Events

    fileprivate func handle(_ event: Int32, code: Int32, from context: EventContext) {
      guard context === events, let player else { return }
      switch event {
      case Int32(PM_MF_EVENT_LOADED):
        guard !isLoaded else { return }
        isLoaded = true
        let media = readMedia(player)
        lastMedia = media
        updateVideoSize(player)
        report?(.ready(duration: media.0, tracks: media.1, audio: media.2, subtitle: nil))
      case Int32(PM_MF_EVENT_SEEKED):
        guard isSeeking else { return }
        isSeeking = false
        report?(.seeked)
      case Int32(PM_MF_EVENT_ENDED):
        // The Media Engine stays in play at the end, so a seek from there would play on while PlatformPlayer shows
        // it paused: pause it, as the other engines are.
        pm_mf_pause(player)
        report?(.ended)
      case Int32(PM_MF_EVENT_ERROR):
        report?(.failed(Self.message(for: code)))
      case Int32(PM_MF_EVENT_METADATA), Int32(PM_MF_EVENT_DURATION), Int32(PM_MF_EVENT_FORMAT):
        updateVideoSize(player)
        guard isLoaded else { return }
        let media = readMedia(player)
        if let last = lastMedia, last.0 == media.0, last.1 == media.1, last.2 == media.2 { return }
        lastMedia = media
        report?(.media(duration: media.0, tracks: media.1, audio: media.2, subtitle: nil))
      default:
        break
      }
    }

    private func updateVideoSize(_ player: OpaquePointer) {
      var width: Int32 = 0
      var height: Int32 = 0
      var aspectX: Int32 = 1
      var aspectY: Int32 = 1
      guard pm_mf_video_size(player, &width, &height, &aspectX, &aspectY) != 0, width > 0, height > 0 else { return }
      // Media Foundation gives the pixel aspect ratio; a few sources give the picture's instead (1920×1080, 16:9).
      var pixelAspect = aspectY > 0 ? CGFloat(aspectX) / CGFloat(aspectY) : 1
      let storage = CGFloat(width) / CGFloat(height)
      if pixelAspect > 0, abs(pixelAspect - storage) < 0.01, abs(storage - 1) > 0.01 { pixelAspect = 1 }
      if pixelAspect <= 0 { pixelAspect = 1 }
      frames.setAspect(storage * pixelAspect)
      report?(.videoSize(CGSize(width: CGFloat(width) * pixelAspect, height: CGFloat(height))))
    }

    // MARK: Media info

    private func readMedia(_ player: OpaquePointer) -> (Double, [PlatformMediaTrack], Int?) {
      let duration = pm_mf_duration(player)
      var tracks: [PlatformMediaTrack] = []
      var audio: [Int32] = []
      var selectedAudio: Int?
      var videoCount = 0
      for stream in 0..<pm_mf_stream_count(player) {
        var kind: Int32 = 0
        var selected: Int32 = 0
        var channels: Int32 = 0
        var rate: Int32 = 0
        var language = [CChar](repeating: 0, count: 64)
        var title = [CChar](repeating: 0, count: 256)
        var codec = [CChar](repeating: 0, count: 64)
        guard
          pm_mf_stream_info(
            player, stream, &kind, &selected, &language, Int32(language.count), &title, Int32(title.count), &codec,
            Int32(codec.count), &channels, &rate) != 0
        else { continue }
        func text(_ buffer: [CChar]) -> String? {
          let value = String(cString: buffer)
          return value.isEmpty ? nil : value
        }
        switch kind {
        case Int32(PM_MF_KIND_VIDEO):
          tracks.append(
            PlatformMediaTrack(
              id: videoCount, kind: .video, codec: text(codec), language: text(language), title: text(title),
              isDefault: videoCount == 0))
          videoCount += 1
        case Int32(PM_MF_KIND_AUDIO):
          let id = audio.count
          if selected != 0, selectedAudio == nil { selectedAudio = id }
          tracks.append(
            PlatformMediaTrack(
              id: id, kind: .audio, codec: text(codec), language: text(language), title: text(title),
              channelCount: channels > 0 ? Int(channels) : nil, sampleRate: rate > 0 ? Int(rate) : nil,
              isDefault: id == 0))
          audio.append(stream)
        default:
          break
        }
      }
      audioStreams = audio
      if let chosenAudio, audio.indices.contains(chosenAudio) { selectedAudio = chosenAudio }
      return (duration, tracks, selectedAudio ?? (audio.isEmpty ? nil : 0))
    }

    // MARK: Errors

    private nonisolated static func describe(_ code: Int32) -> String {
      "0x" + String(UInt32(bitPattern: code), radix: 16, uppercase: true)
    }

    /// What a failure means to the reader: an HRESULT, or a MF_MEDIA_ENGINE_ERR code (1…4).
    nonisolated static func message(for code: Int32) -> String {
      switch UInt32(bitPattern: code) {
      case 1: return "Opening was cancelled."
      case 2: return "The media could not be read over the network."
      case 3: return "The media could not be decoded."
      case 4, 0xC00D_36C4: return "Windows can't play this file's format."
      case 0xC00D_5212:
        return "Windows has no decoder for this file's codec (HEVC, VP9 and AV1 need Microsoft's codec extensions)."
      case 0x8007_0002, 0x8007_0003: return "The file wasn't found."
      case 0x8007_0005: return "The file can't be read (access denied)."
      default: return "The media could not be played (\(describe(code)))."
      }
    }
  }

  /// The C callbacks' context: routes events to the engine on the main queue, and frames to the receiver.
  final class EventContext: @unchecked Sendable {
    @MainActor weak var engine: MediaFoundationEngine?
    let frames: FrameContext

    @MainActor init(engine: MediaFoundationEngine, frames: FrameContext) {
      self.engine = engine
      self.frames = frames
    }
  }

  /// The frame receiver plus the picture's display aspect, which the frame thread reads with each frame.
  final class FrameContext: @unchecked Sendable {
    let receiver = FrameReceiver()
    private let lock = NSLock()
    private var aspect: CGFloat = 16 / 9

    func setAspect(_ value: CGFloat) { lock.withLock { aspect = value } }
    var currentAspect: CGFloat { lock.withLock { aspect } }
  }

  private let eventCallback: pm_mf_event_callback = { context, event, code in
    guard let context else { return }
    let events = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
    // `events` lives until pm_mf_destroy returns, which waits for a callback in progress; the block keeps its own
    // reference.
    let retained = events
    DispatchQueue.main.async {
      MainActor.assumeIsolated { retained.engine?.handle(event, code: code, from: retained) }
    }
  }

  private let frameCallback: pm_mf_frame_callback = { context, data, width, height, stride in
    guard let context, let data, width > 0, height > 0 else { return }
    let frames = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue().frames
    frames.receiver.receive(
      data, width: Int(width), height: Int(height), stride: Int(stride), aspect: frames.currentAspect)
  }
#endif
