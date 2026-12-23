import Foundation

#if os(Android)
  import SwiftUIPortability
#endif

/// The device's VPN, for an app that makes a private network of its own: the app gets a file descriptor it reads and
/// writes IP packets on. On Android with VpnService, which asks the user once and gives an app one tunnel at a time; the
/// app's manifest declares `dev.v57.swiftui.Tunnel`. Not on the other platforms (`isAvailable`): Apple's run a tunnel in
/// an extension (NetworkExtension), and Linux and Windows in a service.
///
/// The routes say what goes through it. Everything else stays as it was.
public enum VPNTunnel {
  public static var isAvailable: Bool {
    #if os(Android)
      true
    #else
      false
    #endif
  }

  /// Whether the user let this app set up a VPN.
  public static var isAllowed: Bool {
    #if os(Android)
      AndroidServices.call("tunnel.allowed")?[0] == "1"
    #else
      false
    #endif
  }

  /// Asks the user when they haven't answered yet. Whether they allow it.
  public static func requestAccess() async -> Bool {
    #if os(Android)
      await AndroidServices.request("tunnel.request")?[0] == "1"
    #else
      false
    #endif
  }

  /// Opens the tunnel, in place of the one before. The descriptor is the caller's to close; nil when the system refuses.
  /// Waits for the system, so not on the main thread. `routes` with their length ("10.0.0.0/8"), `mtu`: the
  /// largest packet. `dns`: the servers the whole device asks meanwhile; none leaves its own.
  public static func open(name: String, addresses: [String], routes: [String], dns: [String] = [], mtu: Int) -> Int32? {
    #if os(Android)
      AndroidServices.call("tunnel.open", [name, String(mtu), addresses.joined(separator: " "), routes.joined(separator: " "), dns.joined(separator: " ")])
        .flatMap { Int32($0[0]) }
    #else
      nil
    #endif
  }

  /// Keeps a socket of this process out of the tunnel: the ones that carry it, when its routes take everything.
  @discardableResult
  public static func protect(_ socket: Int32) -> Bool {
    #if os(Android)
      AndroidServices.call("tunnel.protect", [String(socket)])?[0] == "1"
    #else
      false
    #endif
  }

  /// Ends the system's side, once the descriptor is closed.
  public static func close() {
    #if os(Android)
      _ = AndroidServices.call("tunnel.close")
    #endif
  }

  /// The DNS servers of the network this device is on, not a VPN's: for a tunnel that answers for others. Needs
  /// ACCESS_NETWORK_STATE in the manifest.
  public static var systemDNS: [String] {
    #if os(Android)
      AndroidServices.call("network.dns")?.fields ?? []
    #else
      []
    #endif
  }

  /// `action` runs when the user turned the VPN off in the system, or another app's took its place. One at a time.
  public static func onRevoke(_ action: @escaping @Sendable () -> Void) {
    #if os(Android)
      _ = AndroidServices.call("tunnel.onRevoke", [String(AndroidServices.listen { _ in action() })])
    #endif
  }
}
