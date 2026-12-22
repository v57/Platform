import Foundation
import PlatformDiskUsage
import Testing

#if os(Windows)
  import WinSDK
#endif

@Suite struct DiskUsageTests {
  @Test func countsAHardLinkOnce() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("disk-usage-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("a.bin")
    try Data(repeating: 7, count: 256 * 1024).write(to: file)
    #if os(Android)
      // Android allows no hard links.
      let files = ["a.bin"]
    #else
      let files = ["a.bin", "b.bin"]
      try hardLink(file, to: folder.appendingPathComponent("b.bin"))
    #endif

    let ledger = SharedBlockLedger()
    let measured = DiskUsage.measure([folder.path], ledger: ledger)
    #expect(measured.bytes >= 256 * 1024)
    #expect(measured.bytes < 2 * 256 * 1024)
    // Another item reaching the same file finds it counted.
    let again = DiskUsage.measure([file.path], ledger: ledger)
    if files.count > 1 { #expect(again.sharedElsewhere >= 256 * 1024) }

    var names: [String] = []
    DiskUsage.walk([folder.path]) { entry in
      if !entry.isDirectory { names.append(entry.name) }
      return .descend
    }
    #expect(names.sorted() == files)
    let sizes = DiskUsage.directorySizes(of: folder.path, maxDepth: 64, minBytes: 0)
    #expect(sizes.sizes[folder.path] == measured.bytes)
  }
}

/// A second name for `file`. Foundation's `linkItem` on Windows doesn't make a hard link (the new name is an empty file
/// of its own), so there it's `CreateHardLinkW`.
private func hardLink(_ file: URL, to link: URL) throws {
  #if os(Windows)
    let made = link.path.withCString(encodedAs: UTF16.self) { linkPath in
      file.path.withCString(encodedAs: UTF16.self) { CreateHardLinkW(linkPath, $0, nil) }
    }
    if !made { throw CocoaError(.fileWriteUnknown) }
  #else
    try FileManager.default.linkItem(at: file, to: link)
  #endif
}
