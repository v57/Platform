#if os(Android)
import CAndroidCamera
import Foundation
import SwiftUIPortability

// Android: the NDK's camera2 for the pictures, MediaCodec for the codecs. Permission, the display's rotation, the
// device's temperature and which cameras run together come from the Android side.

/// A picture's memory: NV12, given back to the pool it came from.
final class PictureBuffer: @unchecked Sendable {
  let bytes: UnsafeMutablePointer<UInt8>
  let width: Int
  let height: Int
  private weak var pool: Pool?

  init(width: Int, height: Int, pool: Pool? = nil) {
    self.width = width
    self.height = height
    self.pool = pool
    bytes = pool?.take(width: width, height: height) ?? .allocate(capacity: width * height * 3 / 2)
  }

  deinit {
    if let pool { pool.give(bytes, width: width, height: height) } else { bytes.deallocate() }
  }

  /// Keeps the memory of pictures done with for the next ones, a few of the size in use.
  final class Pool: @unchecked Sendable {
    private let lock = NSLock()
    private var free: [UnsafeMutablePointer<UInt8>] = []
    private var size = 0

    func take(width: Int, height: Int) -> UnsafeMutablePointer<UInt8>? {
      lock.withLock {
        guard width * height == size else {
          free.forEach { $0.deallocate() }
          free = []
          size = width * height
          return nil
        }
        return free.popLast()
      }
    }

    func give(_ bytes: UnsafeMutablePointer<UInt8>, width: Int, height: Int) {
      lock.withLock {
        if width * height == size, free.count < 3 { free.append(bytes) } else { bytes.deallocate() }
      }
    }

    deinit { free.forEach { $0.deallocate() } }
  }
}

/// One captured picture and its time on the capture clock.
public struct CameraFrame: Sendable {
  public let time: Double
  let buffer: PictureBuffer
  public var width: Int { buffer.width }
  public var height: Int { buffer.height }

  /// The picture's brightness as `columns` × `rows` cells, row by row, each the mean of a few samples of its area:
  /// what `MotionDetector` compares.
  public func lumaGrid(columns: Int, rows: Int) -> [UInt8] {
    let samples = 4
    var grid = [UInt8](repeating: 0, count: columns * rows)
    for row in 0..<rows {
      for column in 0..<columns {
        var sum = 0
        for sy in 0..<samples {
          let y = min(height - 1, (row * samples + sy) * height / (rows * samples) + height / (rows * samples * 2))
          for sx in 0..<samples {
            let x = min(width - 1, (column * samples + sx) * width / (columns * samples) + width / (columns * samples * 2))
            sum += Int(buffer.bytes[y * width + x])
          }
        }
        grid[row * columns + column] = UInt8(sum / (samples * samples))
      }
    }
    return grid
  }

  /// The picture as JPEG, scaled down to `maxWidth` at most
  public func jpeg(maxWidth: Int = 1280, quality: Double = 0.7) -> Data? {
    var picture = buffer
    if width > maxWidth {
      let smaller = PictureBuffer(width: maxWidth & ~1, height: (height * maxWidth / width) & ~1)
      pac_scale(buffer.bytes, Int32(width), Int32(height), smaller.bytes, Int32(smaller.width), Int32(smaller.height))
      picture = smaller
    }
    var rgba = Data(count: picture.width * picture.height * 4)
    rgba.withUnsafeMutableBytes { target in
      pac_rgba(picture.bytes, Int32(picture.width), Int32(picture.height), target.baseAddress!.assumingMemoryBound(to: UInt8.self))
    }
    return AndroidServices.call(
      "pictures.encode",
      [String(picture.width), String(picture.height), String(picture.width * 4), "jpeg", String(quality)], bytes: rgba)?.bytes
  }
}

/// This device's cameras and camera access; `CameraRig` captures from them. The app's manifest names
/// `android.permission.CAMERA`.
public enum CameraCapture {
  private static let permission = "android.permission.CAMERA"
  private static let askedKey = "dev.v57.PlatformCamera.asked"

  public static var isAvailable: Bool { true }

  public static var access: CameraAccess {
    if AndroidServices.call("activity.permission", [permission])?[0] == "1" { return .authorized }
    // Android doesn't tell an app it never asked from one that was refused.
    return UserDefaults.standard.bool(forKey: askedKey) ? .denied : .notDetermined
  }

  public static func requestAccess() async -> Bool {
    let allowed = await AndroidServices.request("activity.requestPermission", [permission])?[0] == "1"
    UserDefaults.standard.set(true, forKey: askedKey)
    return allowed
  }

  /// The cameras, the default one first: a security camera looks away from the screen.
  public static func devices() -> [CameraDevice] {
    let order: [CameraDevice.Position] = [.back, .front, .external]
    var counts: [CameraDevice.Position: Int] = [:]
    return identifiers().compactMap { id in
      description(id).map { (id, position($0)) }
    }
    .sorted { order.firstIndex(of: $0.1)! < order.firstIndex(of: $1.1)! }
    .map { id, position in
      let number = counts[position, default: 0] + 1
      counts[position] = number
      let name =
        switch position {
        case .back: "Back Camera"
        case .front: "Front Camera"
        case .external: "External Camera"
        }
      return CameraDevice(id: id, name: number == 1 ? name : "\(name) \(number)", position: position)
    }
  }

  public static var defaultDeviceID: String? { devices().first?.id }

  static func identifiers() -> [String] {
    var found: [String] = []
    withUnsafeMutablePointer(to: &found) { pointer in
      pac_cameras({ context, identifier in
        guard let context, let identifier else { return }
        context.assumingMemoryBound(to: [String].self).pointee.append(String(cString: identifier))
      }, pointer)
    }
    return found
  }

  static func description(_ id: String) -> PACDescription? {
    var description = PACDescription()
    return pac_describe(id, &description) ? description : nil
  }

  private static func position(_ description: PACDescription) -> CameraDevice.Position {
    switch description.facing {
    case 0: .front
    case 1: .back
    default: .external
    }
  }
}

extension PACDescription {
  struct Size { var width, height, fps: Int }

  var allSizes: [Size] {
    withUnsafeBytes(of: sizes) { bytes in
      let values = bytes.bindMemory(to: Int32.self)
      return (0..<Int(sizeCount)).map { Size(width: Int(values[$0 * 3]), height: Int(values[$0 * 3 + 1]), fps: Int(values[$0 * 3 + 2])) }
    }
  }

  var allRanges: [ClosedRange<Int>] {
    withUnsafeBytes(of: ranges) { bytes in
      let values = bytes.bindMemory(to: Int32.self)
      return (0..<Int(rangeCount)).map { Int(values[$0 * 2])...max(Int(values[$0 * 2]), Int(values[$0 * 2 + 1])) }
    }
  }

  /// How fast it goes at a size: the size's own limit, and the exposure's
  func fps(_ size: Size) -> Int { min(size.fps, allRanges.map(\.upperBound).max() ?? size.fps) }

  /// The smallest size at least this big that reaches `fps`, of the same shape if there is one; else the biggest.
  func size(width: Int, height: Int, fps: Int) -> Size? {
    let fast = allSizes.filter { self.fps($0) >= fps }
    let fitting = fast.filter { $0.width >= width && $0.height >= height }
    let shaped = fitting.filter { $0.width * height == $0.height * width }
    func area(_ size: Size) -> Int { size.width * size.height }
    return (shaped.isEmpty ? fitting : shaped).min { area($0) < area($1) }
      ?? (fast.isEmpty ? allSizes : fast).max { area($0) < area($1) }
  }

  /// The range with room for long exposures that reaches `fps` without going far past it.
  func range(fps: Int) -> ClosedRange<Int>? {
    let ranges = allRanges
    let reaching = ranges.filter { $0.upperBound >= fps }
    return reaching.min { ($0.upperBound, $0.lowerBound) < ($1.upperBound, $1.lowerBound) }
      ?? ranges.max { $0.upperBound < $1.upperBound }
  }
}

/// Captures from this device's cameras, several at once where Android says they run together. A camera taken by another
/// app, or by the system while the app has nothing on screen and no camera service running, comes back by itself.
public final class CameraRig: @unchecked Sendable {
  /// The sets of cameras that run together
  private static func sets() -> [Set<String>] {
    (AndroidServices.call("camera.together")?.fields ?? []).map { Set($0.split(separator: ",").map(String.init)) }
  }

  public static var maximumCameras: Int {
    CameraCapture.identifiers().isEmpty ? 0 : max(1, sets().map(\.count).max() ?? 1)
  }

  public static func canRun(together devices: [String]) -> Bool {
    guard devices.count > 1 else { return true }
    let wanted = Set(devices)
    return sets().contains { wanted.isSubset(of: $0) }
  }

  public static func capabilities(of device: String, together: Int = 1) -> CameraCapabilities {
    guard let description = CameraCapture.description(device) else { return CameraCapabilities() }
    let all = description.allSizes
    let sizes = CameraCapabilities.standardSizes.compactMap { width, height -> CameraCapabilities.Size? in
      let fps = all.filter { $0.width >= width && $0.height >= height }.map(description.fps).max()
      return fps.map { CameraCapabilities.Size(width: width, height: height, maxFPS: min($0, 60)) }
    }
    return CameraCapabilities(
      // Cameras together are promised 720p and no more.
      sizes: together > 1 ? sizes.filter { $0.height <= 720 } : sizes, stabilization: description.stabilizes, focus: description.focuses,
      exposure: description.locksExposure, whiteBalance: description.locksWhiteBalance)
  }

  public var onFrame: (@Sendable (String, CameraFrame) -> Void)?
  public var onInterruption: (@Sendable (String) -> Void)?
  public var onBudget: (@Sendable (CameraBudget) -> Void)?

  /// What the camera's callbacks get: which camera, and whose
  private final class Box: @unchecked Sendable {
    weak var rig: CameraRig?
    let device: String
    let orientation: Int
    let isFront: Bool
    let pool = PictureBuffer.Pool()
    /// Seen on the camera's thread only
    var flips = false
    var checked = -Double.infinity

    init(rig: CameraRig, device: String, orientation: Int, isFront: Bool) {
      self.rig = rig
      self.device = device
      self.orientation = orientation
      self.isFront = isFront
    }

    /// Whether the device is held (or stands) the other way up from its camera's picture. Portrait stays sideways, as on
    /// an iPhone.
    func isUpsideDown(at time: Double) -> Bool {
      if time - checked > 1 {
        checked = time
        let rotation = AndroidServices.call("display.rotation").flatMap { Int($0[0]) } ?? 0
        flips = (orientation + (isFront ? rotation : 360 - rotation)) % 360 == 180
      }
      return flips
    }
  }

  private struct Running {
    var configuration: CameraConfiguration
    var camera: OpaquePointer?
    var box: Unmanaged<Box>?
    var settings: PACSettings
  }

  /// Everything below is touched on `queue` only
  private let queue = DispatchQueue(label: "dev.v57.PlatformCamera.rig", qos: .userInitiated)
  private var running: [String: Running] = [:]
  private var slowTimer: DispatchSourceTimer?
  private var retries: DispatchSourceTimer?
  private var thermalListener: Int32 = 0

  public init() {
    thermalListener = AndroidServices.listen { [weak self] _ in
      guard let self else { return }
      self.onBudget?(self.budget)
    }
    AndroidServices.call("device.thermal", [String(thermalListener)])
  }

  deinit {
    AndroidServices.stopListening(thermalListener)
    slowTimer?.cancel()
    retries?.cancel()
    for camera in running.values { Self.close(camera) }
  }

  public func run(_ cameras: [CameraConfiguration]) throws {
    if !cameras.isEmpty {
      guard !CameraCapture.identifiers().isEmpty else { throw CameraError.noDevice }
      guard CameraCapture.access == .authorized else { throw CameraError.notAuthorized }
      guard Self.canRun(together: cameras.map(\.device)) else {
        throw CameraError.failed("These cameras can’t run together on this device.")
      }
    }
    try queue.sync {
      let wanted = Dictionary(cameras.map { ($0.device, $0) }, uniquingKeysWith: { a, _ in a })
      for (id, camera) in running where wanted[id] == nil {
        Self.close(camera)
        running[id] = nil
      }
      var failure: Error?
      for (id, configuration) in wanted {
        do { try apply(configuration, to: id) } catch { failure = error }
      }
      updateTimers()
      if let failure { throw failure }
    }
  }

  public func stop() { try? run([]) }

  public var budget: CameraBudget {
    let pressure: CameraBudget.Pressure =
      switch AndroidServices.call("device.thermal").flatMap({ Int($0[0]) }) ?? 0 {
      case ...0: .nominal
      case 1, 2: .fair
      case 3: .serious
      case 4: .critical
      default: .shutdown
      }
    return CameraBudget(pressure: pressure, factors: pressure > .nominal ? ["temperature"] : [])
  }

  public func estimate(_ cameras: [CameraConfiguration]) -> CameraBudget? { nil }

  public func lockNow(device: String) -> CameraLockedValues? {
    queue.sync {
      guard var entry = running[device], let camera = entry.camera else { return nil }
      entry.settings.locksFocus = true
      entry.settings.locksExposure = true
      entry.settings.locksWhiteBalance = true
      pac_change(camera, entry.settings)
      running[device] = entry
      let values = pac_values(camera)
      return CameraLockedValues(
        iso: values.iso > 0 ? Double(values.iso) : nil,
        shutter: values.exposureNanoseconds > 0 ? Double(values.exposureNanoseconds) / 1e9 : nil)
    }
  }

  // MARK: On the queue

  private func apply(_ configuration: CameraConfiguration, to id: String) throws {
    guard let description = CameraCapture.description(id),
      let size = description.size(width: configuration.width, height: configuration.height, fps: configuration.fps)
    else { throw CameraError.noDevice }
    let range = description.range(fps: configuration.fps)
    var settings = PACSettings()
    settings.width = Int32(size.width)
    settings.height = Int32(size.height)
    settings.slowestFPS = Int32(range?.lowerBound ?? 0)
    settings.fastestFPS = Int32(range?.upperBound ?? 0)
    settings.stabilization = configuration.picture.stabilization && description.stabilizes
    if var entry = running[id], let camera = entry.camera, entry.settings.width == settings.width, entry.settings.height == settings.height {
      let picture = configuration.picture
      settings.locksFocus = picture.focus != .auto
      settings.locksExposure = picture.exposure != .auto
      settings.locksWhiteBalance = picture.whiteBalance != .auto
      entry.configuration = configuration
      entry.settings = settings
      running[id] = entry
      pac_change(camera, settings)
      return
    }
    if let entry = running[id] { Self.close(entry) }
    // Kept even when it doesn't open, to try again.
    running[id] = Running(configuration: configuration, settings: settings)
    let box = Unmanaged.passRetained(
      Box(rig: self, device: id, orientation: Int(description.orientation), isFront: description.facing == 0))
    var status: Int32 = 0
    let camera = pac_open(
      id, settings,
      { context, image, width, height, time in
        guard let context, let image else { return }
        let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
        guard let onFrame = box.rig?.onFrame else { return }
        let buffer = PictureBuffer(width: Int(width), height: Int(height), pool: box.pool)
        pac_copy(image, buffer.bytes, box.isUpsideDown(at: time))
        onFrame(box.device, CameraFrame(time: time, buffer: buffer))
      },
      { context, reason in
        guard let context else { return }
        let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
        box.rig?.stopped(box.device, reason: reason)
      }, box.toOpaque(), &status)
    guard let camera else {
      box.release()
      // ACAMERA_ERROR_CAMERA_IN_USE and MAX_CAMERA_IN_USE
      throw CameraError.failed(
        [-10005, -10006].contains(status)
          ? "Another app is using the camera. It comes back on its own." : "The camera didn’t start (\(status)).")
    }
    running[id]?.camera = camera
    running[id]?.box = box
    // It finds the right picture first, and then stays there.
    if configuration.picture.needsLock { lockSoon([id]) }
  }

  private static func close(_ entry: Running) {
    guard let camera = entry.camera else { return }
    pac_close(camera)
    entry.box?.release()
  }

  /// On the camera's thread
  private func stopped(_ device: String, reason: Int32) {
    onInterruption?(reason == 1 ? "Another app is using the camera. It comes back on its own." : "The camera stopped. It comes back on its own.")
    queue.async { [weak self] in
      guard let self, let entry = running[device] else { return }
      Self.close(entry)
      running[device]?.camera = nil
      running[device]?.box = nil
      updateTimers()
    }
  }

  private func lockSoon(_ ids: [String]) {
    queue.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self else { return }
      for id in ids {
        guard var entry = running[id], let camera = entry.camera else { continue }
        let picture = entry.configuration.picture
        entry.settings.locksFocus = picture.focus != .auto
        entry.settings.locksExposure = picture.exposure != .auto
        entry.settings.locksWhiteBalance = picture.whiteBalance != .auto
        running[id] = entry
        pac_change(camera, entry.settings)
      }
    }
  }

  private func updateTimers() {
    let isSlow = running.values.contains { $0.configuration.picture.isSlow }
    if isSlow, slowTimer == nil {
      slowTimer = timer(every: CameraPicture.slowInterval) { [weak self] in self?.adjustSlowOnes() }
    } else if !isSlow {
      slowTimer?.cancel()
      slowTimer = nil
    }
    let isMissing = running.values.contains { $0.camera == nil }
    if isMissing, retries == nil {
      retries = timer(every: 3) { [weak self] in self?.reopen() }
    } else if !isMissing {
      retries?.cancel()
      retries = nil
    }
  }

  private func timer(every seconds: Double, _ action: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + seconds, repeating: seconds)
    timer.setEventHandler(handler: action)
    timer.resume()
    return timer
  }

  private func adjustSlowOnes() {
    var ids: [String] = []
    for (id, var entry) in running {
      guard entry.configuration.picture.isSlow, let camera = entry.camera else { continue }
      let picture = entry.configuration.picture
      if picture.focus == .slow { entry.settings.locksFocus = false }
      if picture.exposure == .slow { entry.settings.locksExposure = false }
      if picture.whiteBalance == .slow { entry.settings.locksWhiteBalance = false }
      running[id] = entry
      pac_change(camera, entry.settings)
      ids.append(id)
    }
    lockSoon(ids)
  }

  private func reopen() {
    for (id, entry) in running where entry.camera == nil {
      if (try? apply(entry.configuration, to: id)) != nil { onInterruption?("") }
    }
    updateTimers()
  }
}

extension CameraPicture {
  fileprivate var isSlow: Bool { [focus, exposure, whiteBalance].contains(.slow) }
  fileprivate var needsLock: Bool { [focus, exposure, whiteBalance].contains { $0 != .auto } }
}

/// Encodes captured frames to H.264 or HEVC (`format.codec`) for live streaming with MediaCodec: real time, no B-frames,
/// a keyframe every `format.keyframeInterval` seconds. Pictures of another size are scaled (letterboxed) to the
/// format's; frames above the format's frame rate, and those that come while the encoder is busy, are skipped.
public final class VideoEncoder: @unchecked Sendable {
  public static func supports(_ codec: VideoCodec) -> Bool { codec == .h264 || hevcEncodes }
  private static let hevcEncodes = pac_encodes_hevc()

  public let format: VideoFormat
  /// Called on the encoder's thread, in order, for every encoded frame
  public var onFrame: (@Sendable (EncodedVideoFrame) -> Void)?

  private final class Box: @unchecked Sendable {
    weak var encoder: VideoEncoder?
    /// On the encoder's thread only
    var parameterSets: [Data] = []
  }
  private let box = Box()
  private let lock = NSLock()
  private var encoder: OpaquePointer?
  private var lastTime: Double?
  private var forcesKeyframe = false

  public init(format: VideoFormat) throws {
    self.format = format
    var status: Int32 = 0
    let retained = Unmanaged.passRetained(box)
    encoder = pac_encoder_create(
      format.codec == .hevc, Int32(format.width), Int32(format.height), Int32(format.fps), Int32(format.bitrate),
      Float(format.keyframeInterval),
      { context, data, length, time, isKeyframe, _ in
        guard let context, let data else { return }
        let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
        box.encoder?.take(UnsafeBufferPointer(start: data, count: length), time: Double(time) / 1e6, isKeyframe: isKeyframe, box: box)
      }, retained.toOpaque(), &status)
    guard encoder != nil else {
      retained.release()
      throw CameraError.failed("The \(format.codec.title) encoder didn’t start (\(status)).")
    }
    box.encoder = self
  }

  deinit { invalidate() }

  public func setBitrate(_ bitsPerSecond: Int) {
    lock.withLock { if let encoder { pac_encoder_bitrate(encoder, Int32(bitsPerSecond)) } }
  }

  /// The next frame is a keyframe, for a viewer that just joined or lost data
  public func requestKeyframe() { lock.withLock { forcesKeyframe = true } }

  public func encode(_ frame: CameraFrame) {
    lock.withLock {
      // Skips frames that come faster than the format's rate (with a little slack for jitter)
      if let lastTime, frame.time - lastTime < 0.9 / Double(format.fps) { return }
      guard let encoder else { return }
      if forcesKeyframe { pac_encoder_keyframe(encoder) }
      guard pac_encoder_encode(encoder, frame.buffer.bytes, Int32(frame.width), Int32(frame.height), Int64(frame.time * 1e6)) == 0
      else { return }
      lastTime = frame.time
      forcesKeyframe = false
    }
  }

  public func invalidate() {
    let encoder = lock.withLock {
      defer { self.encoder = nil }
      return self.encoder
    }
    guard let encoder else { return }
    let box = box
    // Waits for the encoder's thread, which this may be.
    DispatchQueue.global(qos: .userInitiated).async { [encoder = UInt(bitPattern: encoder)] in
      pac_encoder_destroy(OpaquePointer(bitPattern: encoder))
      Unmanaged.passUnretained(box).release()
    }
  }

  private func take(_ bytes: UnsafeBufferPointer<UInt8>, time: Double, isKeyframe: Bool, box: Box) {
    guard let base = bytes.baseAddress else { return }
    let isHEVC = format.codec == .hevc
    var data = Data(capacity: bytes.count + 16)
    var sets: [Data] = []
    var begin = 0
    var next = pac_next_unit(base, bytes.count, 0, &begin)
    while next < bytes.count {
      let start = begin
      next = pac_next_unit(base, bytes.count, start, &begin)
      guard next > start else { continue }
      let unit = UnsafeBufferPointer(rebasing: bytes[start..<next])
      let kind = isHEVC ? (unit[0] >> 1) & 63 : unit[0] & 31
      switch (isHEVC, kind) {
      case (false, 7), (false, 8), (true, 32), (true, 33), (true, 34): sets.append(Data(unit))
      // Access unit delimiters
      case (false, 9), (true, 35): break
      default:
        withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(unit)
      }
    }
    if sets.count >= (isHEVC ? 3 : 2) { box.parameterSets = sets }
    guard !data.isEmpty else { return }
    onFrame?(
      EncodedVideoFrame(
        codec: format.codec, data: data, isKeyframe: isKeyframe, time: time, duration: 1 / Double(format.fps),
        parameterSets: isKeyframe ? box.parameterSets : [], width: format.width, height: format.height))
  }
}
#endif
