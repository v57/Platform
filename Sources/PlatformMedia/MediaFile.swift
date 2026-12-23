import Foundation

#if os(Android)
  import SwiftUIPortability
#endif

/// What a video or a sound file is, and a video's pictures. Android's MediaMetadataRetriever; not on the other platforms
/// yet (nil).
public enum MediaFile {
  public struct Info: Sendable, Hashable, Codable {
    /// Seconds
    public var duration: Double
    /// The picture's size as it shows; nil for a sound
    public var width: Int?
    public var height: Int?
    public var title: String?
    public var artist: String?
  }

  public static func info(at url: URL) -> Info? {
    #if os(Android)
      guard let answer = AndroidServices.call("media.info", [url.path]) else { return nil }
      func text(_ index: Int) -> String? { answer[index].isEmpty ? nil : answer[index] }
      return Info(duration: Double(answer[0]) ?? 0, width: Int(answer[1]), height: Int(answer[2]), title: text(3), artist: text(4))
    #else
      return nil
    #endif
  }

  /// The picture shown `seconds` into the video as JPEG, its longer side at most `maxPixel`.
  public static func picture(of url: URL, at seconds: Double, maxPixel: Int, quality: Double = 0.8) -> Data? {
    #if os(Android)
      AndroidServices.call("media.frame", [url.path, String(seconds), String(maxPixel), "jpeg", String(quality)])?.bytes
    #else
      nil
    #endif
  }
}
