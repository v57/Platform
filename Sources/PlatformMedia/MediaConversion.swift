import Foundation

#if os(Android)
  import Android
  import CAndroidMedia
#endif

/// A video or a sound made smaller: H.264 or HEVC pictures with AAC sound, in an MP4. MediaCodec on Android; apps have
/// AVFoundation's own writer on Apple platforms, and there's none on Linux and Windows yet (`isAvailable`).
public enum MediaConversion {
  public enum Pictures: Sendable, Hashable {
    /// `quality` from 0 to 1: about half of it looks the same at a fraction of the size.
    case h264(quality: Double)
    case hevc(quality: Double)
    /// Only the sound: an audio file.
    case none
  }

  public struct Failure: LocalizedError, Sendable {
    public let errorDescription: String?
  }

  public static var isAvailable: Bool {
    #if os(Android)
      true
    #else
      false
    #endif
  }

  /// Converts the file at `source` into a new one at `target`. `audioBitrate`: bits a second of sound; nil keeps AAC as it
  /// is and makes other sound AAC. `progress` gets how far it is, 0 to 1, a few times a second. Stops when the task is
  /// cancelled. Throws what's wrong with the file, or what the device can't do.
  public static func convert(
    _ source: URL, to target: URL, pictures: Pictures, audioBitrate: Int? = nil,
    progress: @escaping @Sendable (Double) -> Void = { _ in }
  ) async throws {
    #if os(Android)
      let input = open(source.path, O_RDONLY | O_CLOEXEC)
      guard input >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
      defer { close(input) }
      let size = lseek(input, 0, SEEK_END)
      lseek(input, 0, SEEK_SET)
      let output = open(target.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      guard output >= 0 else { throw CocoaError(.fileWriteUnknown) }
      defer { close(output) }
      var settings = PAMSettings()
      switch pictures {
      case .h264(let quality): (settings.video, settings.quality) = (1, quality)
      case .hevc(let quality): (settings.video, settings.quality) = (2, quality)
      case .none: settings.video = 0
      }
      settings.audioBitrate = Int32(audioBitrate ?? 0)
      let run = Run(progress: progress)
      let failure = await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          // It blocks for as long as it takes: not on one of the few threads async code shares.
          Thread.detachNewThread { [settings] in
            let failure = pam_convert(input, Int64(size), output, settings, { context, done in
              let run = Unmanaged<Run>.fromOpaque(context!).takeUnretainedValue()
              run.progress(done)
              return !run.isStopped
            }, Unmanaged.passUnretained(run).toOpaque())
            continuation.resume(returning: failure.map { String(cString: $0) })
          }
        }
      } onCancel: {
        run.stop()
      }
      withExtendedLifetime(run) {}
      if let failure {
        try? FileManager.default.removeItem(at: target)
        try Task.checkCancellation()
        throw Failure(errorDescription: failure)
      }
      progress(1)
    #else
      throw Failure(errorDescription: "Conversions aren’t supported on this platform yet.")
    #endif
  }

  #if os(Android)
    private final class Run: @unchecked Sendable {
      let progress: @Sendable (Double) -> Void
      private let lock = NSLock()
      private var stopped = false
      init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }
      var isStopped: Bool { lock.withLock { stopped } }
      func stop() { lock.withLock { stopped = true } }
    }
  #endif
}
