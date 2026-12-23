import Foundation

#if os(Android)
  import SwiftUIPortability
#endif

/// Pictures made into another format, turned upright and without their metadata. Android's own encoders; apps have ImageIO
/// on Apple platforms, and there's none on Linux and Windows yet (no `formats`).
public enum ImageConversion {
  public enum Format: String, Sendable, Hashable, Codable, CaseIterable {
    case heic, webp, jpeg, png
  }

  public struct Failure: LocalizedError, Sendable {
    public let errorDescription: String?
  }

  public static var formats: [Format] {
    #if os(Android)
      Format.allCases
    #else
      []
    #endif
  }

  /// `picture`: a file any decoder of the system reads. `quality` from 0 to 1 (PNG keeps every pixel). `maxPixel`: its
  /// longer side at most, never scaled up; nil keeps its size.
  public static func convert(_ picture: Data, to format: Format, quality: Double, maxPixel: Int? = nil) throws -> Data {
    #if os(Android)
      guard let data = AndroidServices.call("pictures.convert", [String(maxPixel ?? 0), format.rawValue, String(quality)], bytes: picture)?.bytes
      else { throw Failure(errorDescription: "This picture couldn’t be made into \(format.rawValue.uppercased()).") }
      return data
    #else
      throw Failure(errorDescription: "Pictures can’t be converted on this platform yet.")
    #endif
  }
}
