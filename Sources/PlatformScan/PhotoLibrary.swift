#if !canImport(Darwin)
  import Foundation
  #if os(Android)
    import SwiftUIPortability
  #endif

  /// Pictures and videos from the user's library, which they pick in the system's own picker: the app sees nothing else
  /// and needs no permission. Android's; on Linux and Windows the library is a folder, and the file dialog opens it.
  public enum PhotoLibrary {
    public enum Kind: String, Sendable { case images, videos, both }

    public static var isAvailable: Bool {
      #if os(Android)
        true
      #else
        false
      #endif
    }

    /// Copies of what the user picked, in the app's temporary folder; none when they backed out.
    public static func pick(_ kind: Kind, limit: Int = 50) async -> [URL] {
      #if os(Android)
        let paths = await AndroidServices.request("pick.photos", [kind.rawValue, String(limit)])?.fields ?? []
        return paths.map { URL(fileURLWithPath: $0) }
      #else
        return []
      #endif
    }
  }
#endif
