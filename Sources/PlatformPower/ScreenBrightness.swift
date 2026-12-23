#if os(iOS)
  import UIKit
#elseif os(Android)
  import SwiftUIPortability
#endif

/// How bright the screen is while the app shows: a device that only has to stay on saves its battery at the lowest.
@MainActor public enum ScreenBrightness {
  /// Whether apps can change it here (iPhone, iPad and Android).
  public static var isAvailable: Bool {
    #if os(iOS) || os(Android)
      true
    #else
      false
    #endif
  }

  #if os(iOS)
    private static var before: (screen: UIScreen, brightness: CGFloat)?
  #endif

  /// The lowest, or back to what it was.
  public static func setLowest(_ lowest: Bool) {
    #if os(iOS)
      if lowest {
        guard before == nil, let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen else { return }
        before = (screen, screen.brightness)
        screen.brightness = 0
      } else if let before {
        before.screen.brightness = before.brightness
        self.before = nil
      }
    #elseif os(Android)
      _ = AndroidServices.call("window.brightness", [lowest ? "0" : ""])
    #endif
  }
}
