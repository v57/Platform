import Foundation
import Testing

@testable import PlatformMedia

struct MatroskaTextTests {
  @Test func readsTracksAndLines() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mkv")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(Self.film(openCluster: false)).write(to: url)
    let file = try MatroskaText(path: url.path)
    #expect(file.tracks.map(\.codec) == ["subrip", "ass"])
    #expect(file.tracks.map(\.language) == ["fre", "eng"])
    #expect(file.tracks.map(\.title) == ["Forcés", nil])
    #expect(file.audioTitles == ["Commentary"])

    let lines = try file.lines(of: [3, 4])
    #expect(lines[3] == [.init(start: 1, end: 3, text: "Salut"), .init(start: 11, end: 12, text: "a < b")])
    #expect(lines[4] == [.init(start: 2, end: 4, text: "Two\nlines, here")])
    #expect(try file.lines(of: [3])[4] == nil)
  }

  /// A recording that never got its lengths written.
  @Test func readsClustersOfUnknownLength() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mkv")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(Self.film(openCluster: true)).write(to: url)
    let lines = try MatroskaText(path: url.path).lines(of: [3])
    #expect(lines[3]?.map(\.start) == [1, 11])
  }

  @Test func refusesOtherFilesAndCutOnes() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mkv")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("ftypisom, not Matroska".utf8).write(to: url)
    #expect(throws: (any Error).self) { try MatroskaText(path: url.path) }
    // Cut anywhere, it reads what is there and never runs past the end.
    let film = Self.film(openCluster: false)
    for length in stride(from: 0, to: film.count, by: 7) {
      try Data(film.prefix(length)).write(to: url)
      if let file = try? MatroskaText(path: url.path) { _ = try file.lines(of: file.tracks.map(\.number)) }
    }
  }

  @Test func showsTheLinesOfAMoment() {
    let lines: [MatroskaText.Line] = [.init(start: 1, end: 5, text: "A"), .init(start: 2, end: 3, text: "B")]
    #expect(MatroskaText.text(at: 0.5, in: lines) == "")
    #expect(MatroskaText.text(at: 1, in: lines) == "A")
    #expect(MatroskaText.text(at: 2.5, in: lines) == "A\nB")
    #expect(MatroskaText.text(at: 3, in: lines) == "A")
    #expect(MatroskaText.text(at: 5, in: lines) == "")
  }

  @Test func dropsMarkup() {
    #expect(MatroskaText.plain(#"<i>One</i> {\an8}two"#, codec: "subrip") == "One two")
    #expect(MatroskaText.plain(#"0,0,Default,,0,0,0,,{\i1}One,{\i0} two\N<three>"#, codec: "ass") == "One, two\n<three>")
  }

  // MARK: A small file

  private static func element(_ id: [UInt8], _ content: [UInt8], isOpen: Bool = false) -> [UInt8] {
    let size = isOpen ? [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] : [0x10 | UInt8(content.count >> 24), UInt8(content.count >> 16 & 0xFF), UInt8(content.count >> 8 & 0xFF), UInt8(content.count & 0xFF)]
    return id + size + content
  }

  private static func entry(_ number: UInt8, type: UInt8, codec: String, _ rest: [UInt8] = []) -> [UInt8] {
    element([0xAE], element([0xD7], [number]) + element([0x83], [type]) + element([0x86], Array(codec.utf8)) + rest)
  }

  private static func group(_ track: UInt8, at time: Int16, _ text: String, duration: UInt16) -> [UInt8] {
    let time = UInt16(bitPattern: time)
    let block = element([0xA1], [0x80 | track, UInt8(time >> 8), UInt8(time & 0xFF), 0] + Array(text.utf8))
    return element([0xA0], block + element([0x9B], [UInt8(duration >> 8), UInt8(duration & 0xFF)]))
  }

  private static func film(openCluster: Bool) -> [UInt8] {
    // The third track's lines lost the "<i>" they all start with.
    let stripped = element(
      [0x6D, 0x80], element([0x62, 0x40], element([0x50, 0x34], element([0x42, 0x54], [3]) + element([0x42, 0x55], Array("<i>".utf8)))))
    let tracks = element(
      [0x16, 0x54, 0xAE, 0x6B],
      entry(1, type: 1, codec: "V_MPEG4/ISO/AVC") + entry(2, type: 2, codec: "A_AAC", element([0x53, 0x6E], Array("Commentary".utf8)))
        + entry(3, type: 17, codec: "S_TEXT/UTF8", element([0x22, 0xB5, 0x9C], Array("fre".utf8)) + element([0x53, 0x6E], Array("Forcés".utf8)) + stripped)
        + entry(4, type: 17, codec: "S_TEXT/ASS") + entry(5, type: 17, codec: "S_HDMV/PGS"))
    let picture = element([0xA3], [0x81, 0, 0, 0x80] + [UInt8](repeating: 0xA0, count: 9000))
    let first = element([0x1F, 0x43, 0xB6, 0x75],
      element([0xE7], [0]) + picture + group(3, at: 1000, "Salut</i>", duration: 2000)
        + group(4, at: 2000, #"0,0,Default,,0,0,0,,Two\Nlines, here"#, duration: 2000) + picture, isOpen: openCluster)
    let second = element([0x1F, 0x43, 0xB6, 0x75],
      element([0xE7], [0x27, 0x10]) + picture + group(3, at: 1000, "a < b", duration: 1000), isOpen: openCluster)
    let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], [0x0F, 0x42, 0x40]))
    return element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
      + element([0x18, 0x53, 0x80, 0x67], info + tracks + first + second, isOpen: openCluster)
  }
}
