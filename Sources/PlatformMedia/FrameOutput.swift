#if os(Linux) || os(Windows)
  import CoreGraphics
  import Foundation
  import Observation

  /// The picture `PlatformVideoView` draws on Linux and Windows: the newest frame and its display aspect.
  @MainActor @Observable final class PlatformVideoOutput {
    var frame: CGImage?
    var aspect: CGFloat = 16 / 9
  }

  /// Takes frames on the engine's thread (GStreamer's streaming thread, the Media Foundation engine's frame thread)
  /// and publishes the newest one on the main queue (frames that arrive while one is waiting replace it).
  final class FrameReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (CGImage, CGFloat)?
    private var scheduled = false
    private var generation = 0
    @MainActor weak var output: PlatformVideoOutput?

    func receive(_ data: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int, aspect: CGFloat) {
      let bytes = Data(bytes: data, count: stride * height)
      guard let provider = CGDataProvider(data: bytes),
        let image = CGImage(
          width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
          provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
      else { return }
      let generation: Int? = lock.withLock {
        pending = (image, aspect)
        guard !scheduled else { return nil }
        scheduled = true
        return self.generation
      }
      guard let generation else { return }
      DispatchQueue.main.async { [self] in
        let frame: (CGImage, CGFloat)? = lock.withLock {
          scheduled = false
          defer { pending = nil }
          return generation == self.generation ? pending : nil
        }
        guard let frame else { return }
        MainActor.assumeIsolated {
          output?.frame = frame.0
          if output?.aspect != frame.1 { output?.aspect = frame.1 }
        }
      }
    }

    /// Drops a frame still on its way (the pipeline was torn down).
    func reset() {
      lock.withLock {
        generation += 1
        pending = nil
      }
    }
  }
#endif
