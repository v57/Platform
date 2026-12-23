import Foundation

/// Fragmented MP4 (ISO BMFF) with one video track, written in Swift: `FragmentedMP4Writer` where there's no
/// AVAssetWriter.
struct FragmentedMP4Muxer {
  let segmentDuration: Double
  private static let timescale = 90_000.0

  private var parameterSets: [Data] = []
  private var frames: [EncodedVideoFrame] = []
  /// The first frame's time: the track starts at 0.
  private var start = 0.0
  private var sequence: UInt32 = 0

  init(segmentDuration: Double) { self.segmentDuration = segmentDuration }

  /// The fragments this frame completes
  mutating func append(_ frame: EncodedVideoFrame) -> [MP4Fragment] {
    var result: [MP4Fragment] = []
    if frame.isKeyframe {
      let isNew = frame.parameterSets != parameterSets
      if let first = frames.first, isNew || frame.time - first.time >= segmentDuration - 0.001 {
        result.append(segment(until: frame.time))
      }
      if isNew {
        parameterSets = frame.parameterSets
        start = frame.time
        sequence = 0
        guard let initialization = Self.initialization(frame) else {
          parameterSets = []
          return result
        }
        result.append(MP4Fragment(kind: .initialization, data: initialization, time: 0, duration: 0))
      }
    }
    if !parameterSets.isEmpty { frames.append(frame) }
    return result
  }

  mutating func finish() -> MP4Fragment? {
    let last = frames.last.map { segment(until: $0.time + $0.duration) }
    parameterSets = []
    return last
  }

  private mutating func segment(until end: Double) -> MP4Fragment {
    defer { frames = [] }
    sequence += 1
    func ticks(_ time: Double) -> UInt64 { UInt64(max(0, ((time - start) * Self.timescale).rounded())) }
    let times = frames.map { ticks($0.time) } + [ticks(end)]
    var run = Data()
    run.big(UInt32(frames.count))
    // How far the data is from the start of the moof box: the boxes around and before it, and its own rows
    let offset = 8 + 16 + 8 + 16 + 20 + 8 + 4 + 8 + frames.count * 12 + 8
    run.big(UInt32(offset))
    for (index, frame) in frames.enumerated() {
      run.big(UInt32(max(1, Int64(times[index + 1]) - Int64(times[index]))))
      run.big(UInt32(frame.data.count))
      // A keyframe depends on nothing; the others do, and aren't sync samples.
      run.big(UInt32(frame.isKeyframe ? 0x0200_0000 : 0x0101_0000))
    }
    let track =
      Self.full("tfhd", flags: 0x020000) { $0.big(UInt32(1)) }
      + Self.full("tfdt", version: 1) { $0.big(times[0]) }
      // Data offset; each sample's duration, size and flags
      + Self.full("trun", flags: 0x000701) { $0.append(run) }
    let moof = Self.box("moof", Self.full("mfhd") { $0.big(sequence) } + Self.box("traf", track))
    assert(moof.count + 8 == offset)
    var data = moof
    data.append(Self.box("mdat", frames.reduce(into: Data()) { $0.append($1.data) }))
    return MP4Fragment(kind: .media, data: data, time: frames[0].time, duration: end - frames[0].time)
  }

  // MARK: The initialization fragment

  private static func initialization(_ frame: EncodedVideoFrame) -> Data? {
    guard let entry = sampleEntry(frame) else { return nil }
    let width = UInt32(frame.width), height = UInt32(frame.height)
    let brands = Data("iso6".utf8) + Data([0, 0, 0, 1]) + Data("iso6iso5mp41".utf8)
    let movie = full("mvhd") { box in
      box.big(UInt32(0)); box.big(UInt32(0)); box.big(UInt32(timescale)); box.big(UInt32(0))
      box.big(UInt32(0x10000)); box.big(UInt16(0x100)); box.append(Data(count: 10))
      box.append(matrix); box.append(Data(count: 24)); box.big(UInt32(2))
    }
    let header = full("tkhd", flags: 7) { box in
      box.big(UInt32(0)); box.big(UInt32(0)); box.big(UInt32(1)); box.big(UInt32(0)); box.big(UInt32(0))
      box.append(Data(count: 16)); box.append(matrix); box.big(width << 16); box.big(height << 16)
    }
    let mediaHeader = full("mdhd") { box in
      box.big(UInt32(0)); box.big(UInt32(0)); box.big(UInt32(timescale)); box.big(UInt32(0))
      box.big(UInt16(0x55C4)); box.big(UInt16(0))
    }
    let handler = full("hdlr") { box in
      box.big(UInt32(0)); box.append(Data("vide".utf8)); box.append(Data(count: 12)); box.append(Data("Video\0".utf8))
    }
    let tables =
      full("stsd") { $0.big(UInt32(1)); $0.append(entry) } + full("stts") { $0.big(UInt32(0)) }
      + full("stsc") { $0.big(UInt32(0)) } + full("stsz") { $0.big(UInt64(0)) } + full("stco") { $0.big(UInt32(0)) }
    let information =
      full("vmhd", flags: 1) { $0.append(Data(count: 8)) }
      + box("dinf", full("dref") { $0.big(UInt32(1)); $0.append(full("url ", flags: 1) { _ in }) }) + box("stbl", tables)
    let track = box("trak", header + box("mdia", mediaHeader + handler + box("minf", information)))
    let extends = box("mvex", full("trex") { box in
      box.big(UInt32(1)); box.big(UInt32(1)); box.append(Data(count: 12))
    })
    return box("ftyp", brands) + box("moov", movie + track + extends)
  }

  private static func sampleEntry(_ frame: EncodedVideoFrame) -> Data? {
    let sets = frame.parameterSets
    let isHEVC = frame.codec == .hevc
    guard let configuration = isHEVC ? hevcConfiguration(sets) : h264Configuration(sets) else { return nil }
    var entry = Data(count: 6)
    entry.big(UInt16(1))
    entry.append(Data(count: 16))
    entry.big(UInt16(frame.width)); entry.big(UInt16(frame.height))
    entry.big(UInt32(0x480000)); entry.big(UInt32(0x480000)); entry.big(UInt32(0)); entry.big(UInt16(1))
    entry.append(Data(count: 32))
    entry.big(UInt16(24)); entry.big(UInt16(0xFFFF))
    entry.append(box(isHEVC ? "hvcC" : "avcC", configuration))
    return box(isHEVC ? "hvc1" : "avc1", entry)
  }

  private static func h264Configuration(_ sets: [Data]) -> Data? {
    let sps = sets.filter { ($0.first ?? 0) & 31 == 7 }, pps = sets.filter { ($0.first ?? 0) & 31 == 8 }
    guard let first = sps.first.map({ [UInt8]($0) }), first.count >= 4, !pps.isEmpty else { return nil }
    var data = Data([1, first[1], first[2], first[3], 0xFF, 0xE0 | UInt8(sps.count)])
    for set in sps { data.big(UInt16(set.count)); data.append(set) }
    data.append(UInt8(pps.count))
    for set in pps { data.big(UInt16(set.count)); data.append(set) }
    // The High profiles say their colour format: 4:2:0, 8 bits.
    if [100, 110, 122, 144].contains(first[1]) { data.append(contentsOf: [0xFD, 0xF8, 0xF8, 0]) }
    return data
  }

  private static func hevcConfiguration(_ sets: [Data]) -> Data? {
    func kind(_ set: Data) -> UInt8 { ((set.first ?? 0) >> 1) & 63 }
    guard let vps = sets.first(where: { kind($0) == 32 }) else { return nil }
    // The profile and level come right after the VPS's first six bytes, once the emulation prevention bytes are out.
    var plain: [UInt8] = [], zeros = 0
    for byte in vps {
      if zeros >= 2, byte == 3 { zeros = 0; continue }
      zeros = byte == 0 ? zeros + 1 : 0
      plain.append(byte)
    }
    guard plain.count >= 18 else { return nil }
    let layers = (plain[3] >> 1) & 7, nested = plain[3] & 1
    var data = Data([1])
    data.append(contentsOf: plain[6..<18])
    // No parallelism hints; 4:2:0, 8 bits; frame rate unknown; lengths of four bytes
    data.append(contentsOf: [0xF0, 0, 0xFC, 0xFD, 0xF8, 0xF8, 0, 0, (layers + 1) << 3 | nested << 2 | 3, 3])
    for wanted: UInt8 in [32, 33, 34] {
      let units = sets.filter { kind($0) == wanted }
      data.append(0x80 | wanted)
      data.big(UInt16(units.count))
      for unit in units { data.big(UInt16(unit.count)); data.append(unit) }
    }
    return data
  }

  private static let matrix: Data = {
    var data = Data()
    for value: UInt32 in [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] { data.big(value) }
    return data
  }()

  private static func box(_ kind: String, _ content: Data) -> Data {
    var data = Data(capacity: content.count + 8)
    data.big(UInt32(content.count + 8))
    data.append(Data(kind.utf8))
    data.append(content)
    return data
  }

  private static func full(_ kind: String, version: UInt8 = 0, flags: UInt32 = 0, _ content: (inout Data) -> Void) -> Data {
    var data = Data()
    data.big(UInt32(version) << 24 | flags)
    content(&data)
    return box(kind, data)
  }
}

extension Data {
  fileprivate mutating func big<Value: FixedWidthInteger>(_ value: Value) {
    Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
  }
}
