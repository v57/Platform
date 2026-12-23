#if os(Android)
import CAndroidCamera
import Foundation
import SwiftUI

/// `CameraVideoRenderer`'s surface and the decoder drawing into it.
@MainActor @Observable
final class AndroidPicture {
  @ObservationIgnored let surface = AndroidSurface(takesInput: false)
  @ObservationIgnored nonisolated let decoder = StreamDecoder()
  /// The pictures' size, once one was decoded
  private(set) var size: CGSize?

  init() {
    surface.onWindow = { [decoder] window in decoder.setWindow(window) }
    decoder.onSize = { [weak self] size in Task { @MainActor in self?.size = size } }
  }
}

/// Decodes a stream frame by frame into the window it has, on a queue of its own.
final class StreamDecoder: @unchecked Sendable {
  var onSize: (@Sendable (CGSize) -> Void)?
  /// Everything below is touched on `queue` only
  private let queue = DispatchQueue(label: "dev.v57.PlatformCamera.view", qos: .userInteractive)
  private var window: UnsafeMutableRawPointer?
  private var decoder: OpaquePointer?
  private var parameterSets: [Data] = []
  private var waitsForKeyframe = true
  /// Frames given to the queue it hasn't got to: with too many it starts over at the next keyframe.
  private let backlog = NSLock()
  private var waiting = 0

  deinit {
    if let decoder { pac_decoder_destroy(decoder) }
    if let window { pac_window_release(window) }
  }

  /// nil: drawing has stopped when this returns.
  func setWindow(_ new: UnsafeMutableRawPointer?) {
    nonisolated(unsafe) let new = new
    queue.sync {
      stop()
      if let window { pac_window_release(window) }
      if let new { pac_window_retain(new) }
      window = new
    }
  }

  func enqueue(_ frame: EncodedVideoFrame) {
    let isLate = backlog.withLock {
      waiting += 1
      return waiting > 30
    }
    queue.async { [weak self] in
      guard let self else { return }
      backlog.withLock { waiting -= 1 }
      if isLate { waitsForKeyframe = true }
      show(frame)
    }
  }

  func reset() { queue.async { [weak self] in self?.stop() } }

  private func stop() {
    if let decoder { pac_decoder_destroy(decoder) }
    decoder = nil
    parameterSets = []
    waitsForKeyframe = true
  }

  private func show(_ frame: EncodedVideoFrame) {
    guard let window else { return }
    if frame.isKeyframe {
      if frame.parameterSets != parameterSets || decoder == nil {
        stop()
        parameterSets = frame.parameterSets
        var status: Int32 = 0
        decoder = pac_decoder_create(
          frame.codec == .hevc, window, Int32(frame.width), Int32(frame.height),
          { context, width, height in
            guard let context else { return }
            Unmanaged<StreamDecoder>.fromOpaque(context).takeUnretainedValue().onSize?(CGSize(width: Int(width), height: Int(height)))
          }, Unmanaged.passUnretained(self).toOpaque(), &status)
      }
      waitsForKeyframe = false
    }
    guard !waitsForKeyframe, let decoder else { return }
    let data = frame.annexB
    let status = data.withUnsafeBytes {
      pac_decoder_decode(decoder, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count, Int64(frame.time * 1e6))
    }
    // A skipped frame breaks the ones after it; a failed decoder is made anew.
    if status == -1 { waitsForKeyframe = true } else if status != 0 { stop() }
  }
}

struct AndroidPictureView: View {
  let picture: AndroidPicture

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        Color.black
        AndroidSurfaceView(surface: picture.surface)
      }
      .clipped()
      .onAppear { place(in: proxy.size) }
      .onChange(of: proxy.size) { _, size in place(in: size) }
      .onChange(of: picture.size) { place(in: proxy.size) }
    }
  }

  /// Fits the picture in the view.
  private func place(in bounds: CGSize) {
    guard let size = picture.size, size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return }
    let scale = min(bounds.width / size.width, bounds.height / size.height)
    let fitted = CGSize(width: size.width * scale, height: size.height * scale)
    picture.surface.contentFrame = CGRect(
      x: (bounds.width - fitted.width) / 2, y: (bounds.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
  }
}
#endif
