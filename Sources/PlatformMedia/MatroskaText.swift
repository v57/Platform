import Foundation

/// The text subtitles of a Matroska file (`.mkv`, `.webm`): SubRip and SubStation Alpha tracks, whose lines sit between
/// the pictures and the sound. For the systems whose player shows no such tracks (Android's).
///
/// ```swift
/// let file = try MatroskaText(path: path)
/// let lines = try file.lines(of: file.tracks.map(\.number))[file.tracks[0].number]
/// ```
///
/// Tracks packed with zlib are left out.
struct MatroskaText: Sendable {
  struct Track: Hashable, Sendable {
    /// The file's own number for the track.
    var number: Int
    /// "subrip" or "ass".
    var codec: String
    /// As the file has it ("eng", "pt-BR"); `nil` when undetermined.
    var language: String?
    var title: String?
    var isDefault: Bool
    /// Bytes the file took off the front of every line.
    fileprivate var prefix: [UInt8] = []
  }

  struct Line: Hashable, Sendable {
    var start: Double
    var end: Double
    var text: String
  }

  let tracks: [Track]
  /// The names the file gives its audio tracks, in order: the system's player doesn't tell them.
  let audioTitles: [String?]
  private let path: String
  private let firstCluster: UInt64
  private let segmentEnd: UInt64
  /// Seconds per tick of the file's clock.
  private let tick: Double

  /// Reads the file's track list. Throws when it isn't Matroska.
  init(path: String) throws {
    self.path = path
    let file = try Reader(path: path)
    guard let head = file.element(at: 0, end: file.size), head.id == 0x1A45_DFA3,
      let segment = file.element(at: head.end, end: file.size), segment.id == 0x1853_8067
    else { throw CocoaError(.fileReadCorruptFile) }
    segmentEnd = segment.end
    var tracks: [Track] = []
    var audioTitles: [String?] = []
    var nanoseconds = 1_000_000.0
    var cluster = segment.end
    var at = segment.start
    while let element = file.element(at: at, end: segment.end) {
      switch element.id {
      case 0x1549_A966:  // Info
        file.children(of: element) { if $0.id == 0x2A_D7B1 { nanoseconds = Double(file.unsigned($0)) } }
      case 0x1654_AE6B:  // Tracks
        file.children(of: element) { entry in
          guard entry.id == 0xAE else { return }
          let (type, track) = Self.track(entry, in: file)
          if type == 2 { audioTitles.append(track?.title) }
          if type == 17, let track, !track.codec.isEmpty { tracks.append(track) }
        }
      case 0x1F43_B675:  // Cluster: the media starts here.
        cluster = at
      default: break
      }
      if cluster != segment.end { break }
      at = element.end
    }
    self.tracks = tracks
    self.audioTitles = audioTitles
    firstCluster = cluster
    tick = nanoseconds / 1_000_000_000
  }

  /// The lines of the tracks with these numbers, by track, in the order they show. Walks the whole file, skipping the
  /// pictures and the sound: a film takes a second or so, so call it off the main thread. Cancelling the task ends it.
  func lines(of numbers: [Int]) throws -> [Int: [Line]] {
    let wanted = Dictionary(uniqueKeysWithValues: tracks.filter { numbers.contains($0.number) }.map { ($0.number, $0) })
    var found: [Int: [Line]] = [:]
    let file = try Reader(path: path)
    var at = firstCluster
    while let cluster = file.element(at: at, end: segmentEnd) {
      try Task.checkCancellation()
      if cluster.id == 0x1F43_B675 {
        var time = 0
        // A cluster of unknown length (a live recording) ends where the next one starts.
        var inside = cluster.start
        while let element = file.element(at: inside, end: cluster.end) {
          if cluster.isOpen, element.id == 0x1F43_B675 || element.id == 0x1C53_BB6B { break }
          switch element.id {
          case 0xE7: time = Int(file.unsigned(element))
          case 0xA3: add(element, duration: nil, clusterTime: time)
          case 0xA0:
            var block: Element?
            var duration: Int?
            file.children(of: element) {
              if $0.id == 0xA1 { block = $0 }
              if $0.id == 0x9B { duration = Int(file.unsigned($0)) }
            }
            if let block { add(block, duration: duration, clusterTime: time) }
          default: break
          }
          inside = element.end
        }
        at = cluster.isOpen ? inside : cluster.end
      } else {
        at = cluster.end
      }
    }

    func add(_ block: Element, duration: Int?, clusterTime: Int) {
      guard let (number, length) = file.variable(at: block.start, keepsMarker: false), let track = wanted[Int(number)]
      else { return }
      let header = block.start + UInt64(length)
      let bytes = file.bytes(at: header, count: 3)
      // Lines are small; anything else here is a broken file.
      guard bytes.count == 3, block.end > header + 3, block.end - header < 1 << 20 else { return }
      let start = Double(clusterTime + Int(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1])))) * tick
      let raw = track.prefix + file.bytes(at: header + 3, count: Int(block.end - header - 3))
      let text = Self.plain(String(decoding: raw, as: UTF8.self), codec: track.codec)
      guard !text.isEmpty else { return }
      found[track.number, default: []].append(Line(start: start, end: start + (duration.map { Double($0) * tick } ?? 4), text: text))
    }
    return found.mapValues { $0.sorted { $0.start < $1.start } }
  }

  /// What shows at `time`: overlapping lines above each other.
  static func text(at time: Double, in lines: [Line]) -> String {
    // The first line that starts after now.
    var low = 0
    var high = lines.count
    while low < high {
      let middle = (low + high) / 2
      if lines[middle].start <= time { low = middle + 1 } else { high = middle }
    }
    // Overlaps are short: the lines just before are enough to look at.
    return lines[max(0, low - 24)..<low].filter { $0.end > time }.map(\.text).joined(separator: "\n")
  }

  /// A line without its markup: SubRip's `<i>` and SubStation's `{\an8}`, `\N` and leading fields.
  static func plain(_ line: String, codec: String) -> String {
    var text = Substring(line)
    if codec == "ass" {
      // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
      let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
      text = fields.count == 9 ? fields[8] : ""
    }
    var result = ""
    var skipped = ""
    var closing: Character?
    for character in text {
      if let end = closing {
        skipped.append(character)
        if character == end {
          closing = nil
          skipped = ""
        }
      } else if character == "{" || (character == "<" && codec != "ass") {
        closing = character == "{" ? "}" : ">"
        skipped = String(character)
      } else {
        result.append(character)
      }
    }
    // An opening mark that never closes was text ("a < b").
    result += skipped
    if codec == "ass" {
      for (mark, plain) in [("\\N", "\n"), ("\\n", "\n"), ("\\h", " ")] { result = result.replacingOccurrences(of: mark, with: plain) }
    }
    return result.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines.union(["\0"]))
  }

  private static func track(_ entry: Element, in file: Reader) -> (type: UInt64, track: Track?) {
    var type: UInt64 = 0
    var track = Track(number: 0, codec: "", language: "eng", title: nil, isDefault: true)
    var isPacked = false
    file.children(of: entry) { field in
      switch field.id {
      case 0xD7: track.number = Int(file.unsigned(field))
      case 0x83: type = file.unsigned(field)
      case 0x86:
        switch file.string(field) {
        case "S_TEXT/UTF8", "S_TEXT/ASCII": track.codec = "subrip"
        case "S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA": track.codec = "ass"
        default: break
        }
      case 0x22_B59C, 0x22_B59D: track.language = file.string(field)
      case 0x536E: track.title = file.string(field)
      case 0x88: track.isDefault = file.unsigned(field) != 0
      case 0x6D80:  // ContentEncodings
        file.children(of: field) { encoding in
          file.children(of: encoding) { part in
            if part.id == 0x5035 { isPacked = true }  // encrypted
            guard part.id == 0x5034 else { return }
            var algorithm: UInt64 = 0
            var settings: [UInt8] = []
            file.children(of: part) {
              if $0.id == 0x4254 { algorithm = file.unsigned($0) }
              if $0.id == 0x4255 { settings = file.bytes(at: $0.start, count: Int(min($0.end - $0.start, 1 << 16))) }
            }
            if algorithm == 3 { track.prefix = settings } else { isPacked = true }
          }
        }
      default: break
      }
    }
    if track.language == "und" { track.language = nil }
    if track.title?.isEmpty == true { track.title = nil }
    if isPacked { track.codec = "" }
    return (type, track)
  }

  /// An element of the file: where its content starts and ends.
  fileprivate struct Element {
    var id: UInt64
    var start: UInt64
    var end: UInt64
    /// The file doesn't say how long it is.
    var isOpen: Bool
  }

  /// Reads the file in small steps, so skipping the pictures costs nothing.
  fileprivate final class Reader {
    let size: UInt64
    private let handle: FileHandle
    private var window: [UInt8] = []
    private var windowStart: UInt64 = 0

    init(path: String) throws {
      handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
      size = try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    func bytes(at offset: UInt64, count: Int) -> [UInt8] {
      if offset < windowStart || offset + UInt64(count) > windowStart + UInt64(window.count) {
        guard offset < size, (try? handle.seek(toOffset: offset)) != nil,
          let data = try? handle.read(upToCount: max(count, 4096))
        else { return [] }
        window = [UInt8](data)
        windowStart = offset
      }
      let first = Int(offset - windowStart)
      return Array(window[first..<min(first + count, window.count)])
    }

    /// A variable-length number and how many bytes it takes; `nil` at the end of the file.
    func variable(at offset: UInt64, keepsMarker: Bool) -> (value: UInt64, length: Int)? {
      guard let first = bytes(at: offset, count: 1).first, first != 0 else { return nil }
      let length = first.leadingZeroBitCount + 1
      let all = bytes(at: offset, count: length)
      guard all.count == length else { return nil }
      var value = keepsMarker ? UInt64(first) : UInt64(first) & (0xFF >> UInt64(length))
      for byte in all.dropFirst() { value = value << 8 | UInt64(byte) }
      return (value, length)
    }

    func element(at offset: UInt64, end: UInt64) -> Element? {
      guard offset < end, let id = variable(at: offset, keepsMarker: true), id.length <= 4,
        let length = variable(at: offset + UInt64(id.length), keepsMarker: false)
      else { return nil }
      let start = offset + UInt64(id.length + length.length)
      let isOpen = length.value == (1 << UInt64(7 * length.length)) - 1
      let (sum, overflows) = start.addingReportingOverflow(length.value)
      return Element(id: id.value, start: start, end: isOpen || overflows ? end : min(sum, end), isOpen: isOpen)
    }

    func children(of parent: Element, _ body: (Element) -> Void) {
      var at = parent.start
      while let child = element(at: at, end: parent.end) {
        body(child)
        at = child.end
      }
    }

    func unsigned(_ element: Element) -> UInt64 {
      bytes(at: element.start, count: Int(min(element.end - element.start, 8))).reduce(0) { $0 << 8 | UInt64($1) }
    }

    func string(_ element: Element) -> String {
      String(decoding: bytes(at: element.start, count: Int(min(element.end - element.start, 4096))).prefix { $0 != 0 }, as: UTF8.self)
    }
  }
}
