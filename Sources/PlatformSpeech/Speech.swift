import Foundation

#if os(Android)
  import SwiftUIPortability
#endif

/// Text read aloud by the device's own voices, into a file. On Android with the speech engine the device has set up, its
/// voices that need no network; not on the other platforms yet (`isAvailable`).
public enum SpeechFile {
  public struct Failure: LocalizedError, Sendable {
    public let errorDescription: String?
  }

  public static var isAvailable: Bool {
    #if os(Android)
      true
    #else
      false
    #endif
  }

  /// The languages (BCP 47: "en-US") there is a voice for on this device.
  public static func languages() async -> [String] {
    #if os(Android)
      await AndroidServices.request("speech.languages")?.fields ?? []
    #else
      []
    #endif
  }

  /// Reads `text` into a new WAV file at `target`. `language`: the device's own when nil. `rate`: 1 is normal, 2 twice as
  /// fast.
  public static func write(_ text: String, language: String? = nil, rate: Double = 1, to target: URL) async throws {
    #if os(Android)
      guard let answer = await AndroidServices.request("speech.write", [text, language ?? "", String(rate), target.path])
      else { throw Failure(errorDescription: "This device has no speech.") }
      if let failure = answer.fields.first { throw Failure(errorDescription: failure) }
    #else
      throw Failure(errorDescription: "Speech isn’t supported on this platform yet.")
    #endif
  }
}

/// The language a text is in, found on the device.
public enum TextLanguage {
  public struct Guess: Sendable, Hashable, Codable {
    /// BCP 47: "en"
    public var language: String
    /// 0 to 1
    public var confidence: Double
  }

  /// The likeliest first; empty when it can't tell, or on platforms without this yet.
  public static func detect(_ text: String) -> [Guess] {
    #if os(Android)
      let fields = AndroidServices.call("text.language", [text])?.fields ?? []
      return stride(from: 0, to: fields.count - 1, by: 2).map { Guess(language: fields[$0], confidence: Double(fields[$0 + 1]) ?? 0) }
    #else
      return []
    #endif
  }
}
