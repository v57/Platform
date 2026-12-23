#if os(Android)
  import SwiftUIPortability
#endif

/// Work that goes on while the app isn't in front: something the user turned on and expects to keep running (a server
/// that serves, a camera that watches). On Android it's a foreground service with a notification that says what runs;
/// the app's manifest declares `dev.v57.swiftui.KeepRunning` with the kinds it uses. Computers don't stop apps in the
/// background, and iOS gives no app this (`nil` on both).
///
/// Start it while the app is in front. Several run at once behind one notification. Released, it ends.
///
/// ```swift
/// running = BackgroundRun("Running a hub", detail: "192.168.1.5:1997", kind: .server)
/// ```
@MainActor public final class BackgroundRun {
  public enum Kind: String, Sendable {
    case camera
    /// Plays something
    case media
    /// Serves other devices
    case server = "special"
  }

  public let title: String
  /// Shown under the title; may change while it runs.
  public var detail: String { didSet { if detail != oldValue { Self.update() } } }
  public let kind: Kind
  private var cleanup: Cleanup?

  #if os(Android)
    private static var running: [ObjectIdentifier: Weak] = [:]
    private struct Weak { weak var run: BackgroundRun? }
  #endif

  public init?(_ title: String, detail: String, kind: Kind) {
    self.title = title
    self.detail = detail
    self.kind = kind
    #if os(Android)
      let id = ObjectIdentifier(self)
      Self.running[id] = Weak(run: self)
      cleanup = Cleanup {
        Self.running[id] = nil
        Self.update()
      }
      Self.update()
    #else
      return nil
    #endif
  }

  /// Ends it (also when it's released).
  public func end() { cleanup?.run() }

  deinit { cleanup?.runOnMain() }

  private static func update() {
    #if os(Android)
      let runs = running.values.compactMap(\.run).sorted { $0.title < $1.title }
      guard !runs.isEmpty else {
        _ = AndroidServices.call("background.stopRunning")
        return
      }
      let detail = runs.count == 1 ? runs[0].detail : runs.map { $0.detail.isEmpty ? $0.title : "\($0.title): \($0.detail)" }.joined(separator: "\n")
      let title = runs.map(\.title).joined(separator: ", ")
      _ = AndroidServices.call("background.keepRunning", [title, detail, Set(runs.map(\.kind.rawValue)).sorted().joined(separator: ",")])
    #endif
  }
}
