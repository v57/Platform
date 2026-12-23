#if os(Android)
import CAndroidCamera
import Foundation
import SwiftUI
import SwiftUIPortability

extension CameraFrame {
  /// The picture's brightness at full size, one byte a pixel, row by row
  public var luma: [UInt8] { Array(UnsafeBufferPointer(start: buffer.bytes, count: width * height)) }
}

/// The back camera's live picture for a view, with every picture given to `onFrame` too: for reading codes and the
/// like, where nothing is kept or sent. It runs from `start()` to `stop()`.
@MainActor
@Observable
public final class CameraViewfinder {
  public enum State: Sendable, Equatable {
    case starting, running, denied, unavailable
  }

  public private(set) var state = State.starting
  /// Clockwise degrees the picture turns to stand upright as the device is held now
  private(set) var turn = 0
  @ObservationIgnored let renderer = CameraVideoRenderer()
  @ObservationIgnored private var rig: CameraRig?
  @ObservationIgnored private var encoder: VideoEncoder?
  @ObservationIgnored private let onFrame: @Sendable (CameraFrame) -> Void

  /// - Parameter onFrame: gets every picture on the camera's thread, sideways in portrait
  public init(onFrame: @escaping @Sendable (CameraFrame) -> Void) { self.onFrame = onFrame }

  /// Asks for the camera the first time.
  public func start() async {
    guard rig == nil else { return }
    let isAllowed = CameraCapture.access == .authorized
    guard isAllowed else {
      state = await CameraCapture.requestAccess() ? .starting : .denied
      if state == .starting { await start() }
      return
    }
    guard let device = CameraCapture.defaultDeviceID,
      let encoder = try? VideoEncoder(format: VideoFormat(width: 1280, height: 720, fps: 30, bitrate: 6_000_000))
    else {
      state = .unavailable
      return
    }
    let rig = CameraRig()
    encoder.onFrame = { [renderer] in renderer.enqueue($0) }
    rig.onFrame = { [onFrame] _, frame in
      encoder.encode(frame)
      onFrame(frame)
    }
    do {
      try rig.run([CameraConfiguration(device: device, width: 1280, height: 720, fps: 30)])
    } catch {
      state = .unavailable
      return
    }
    self.rig = rig
    self.encoder = encoder
    state = .running
    updateTurn()
  }

  public func stop() {
    rig?.stop()
    encoder?.invalidate()
    rig = nil
    encoder = nil
    renderer.reset()
    state = .starting
  }

  /// The rig turns a picture that's upside down itself; one on its side is left to the view.
  func updateTurn() {
    guard let device = CameraCapture.defaultDeviceID, let camera = CameraCapture.description(device) else { return }
    let rotation = AndroidServices.call("display.rotation").flatMap { Int($0[0]) } ?? 0
    let total = (Int(camera.orientation) + (camera.facing == 0 ? rotation : 360 - rotation)) % 360
    turn = total % 180 == 0 ? 0 : total
  }
}

/// A viewfinder's picture, filling the view.
public struct CameraViewfinderView: View {
  let viewfinder: CameraViewfinder

  public init(_ viewfinder: CameraViewfinder) { self.viewfinder = viewfinder }

  public var body: some View {
    GeometryReader { proxy in
      let isTurned = viewfinder.turn != 0
      let across = isTurned ? proxy.size.height : proxy.size.width
      let down = isTurned ? proxy.size.width : proxy.size.height
      let scale = max(across / 16, down / 9)
      CameraVideoView(renderer: viewfinder.renderer)
        .frame(width: 16 * scale, height: 9 * scale)
        .rotationEffect(.degrees(Double(viewfinder.turn)))
        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        // The device was turned
        .onChange(of: proxy.size) { viewfinder.updateTurn() }
    }
    .clipped()
  }
}
#endif
