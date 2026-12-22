import Foundation
#if canImport(Android)
import Android
#endif

#if canImport(Network) && canImport(Darwin)
import Network
#endif

/// How the device reaches the network now.
public enum NetworkInterfaceKind: String, Sendable, Hashable {
  case wifi, cellular, ethernet, other
}

/// The kind of network the device uses now. Network.framework's path monitor on Apple platforms; on Linux the
/// interface of the default route, read when asked (/proc/net/route and /sys/class/net).
public final class NetworkMonitor: @unchecked Sendable {
  public static let shared = NetworkMonitor()

  #if canImport(Network) && canImport(Darwin)
  private let monitor = NWPathMonitor()
  private let lock = NSLock()
  private var path: NWPath?
  #endif

  public init() {
    #if canImport(Network) && canImport(Darwin)
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      lock.withLock { self.path = path }
    }
    monitor.start(queue: DispatchQueue(label: "dev.v57.Platform.network"))
    #endif
  }

  deinit {
    #if canImport(Network) && canImport(Darwin)
    monitor.cancel()
    #endif
  }

  /// The interface kind in use, `nil` while offline
  public var interface: NetworkInterfaceKind? {
    #if canImport(Network) && canImport(Darwin)
    guard let path = lock.withLock({ path }), path.status == .satisfied else { return nil }
    if path.usesInterfaceType(.wifi) { return .wifi }
    if path.usesInterfaceType(.cellular) { return .cellular }
    if path.usesInterfaceType(.wiredEthernet) { return .ethernet }
    return .other
    #elseif os(Linux)
    guard let name = Self.defaultRouteInterface() else { return nil }
    let folder = "/sys/class/net/\(name)"
    if FileManager.default.fileExists(atPath: folder + "/wireless") || FileManager.default.fileExists(atPath: folder + "/phy80211") {
      return .wifi
    }
    if name.hasPrefix("wwan") || name.hasPrefix("rmnet") { return .cellular }
    // ARPHRD_ETHER, and a physical device (virtual ones like bridges and tunnels have none)
    let type = (try? String(contentsOfFile: folder + "/type", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    if type == "1", FileManager.default.fileExists(atPath: folder + "/device") { return .ethernet }
    return .other
    #elseif os(Android)
    // Android keeps its routes from apps: the interfaces that are up and have an address tell enough.
    let names = Self.activeInterfaces()
    func has(_ prefixes: String...) -> Bool { names.contains { name in prefixes.contains { name.hasPrefix($0) } } }
    if has("eth") { return .ethernet }
    if has("wlan") { return .wifi }
    if has("rmnet", "ccmni", "wwan") { return .cellular }
    return names.isEmpty ? nil : .other
    #else
    return nil
    #endif
  }

  #if os(Android)
  private static func activeInterfaces() -> Set<String> {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return [] }
    defer { freeifaddrs(list) }
    var names: Set<String> = []
    for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
      guard let address = entry.pointee.ifa_addr, let name = entry.pointee.ifa_name else { continue }
      // IFF_RUNNING and IFF_LOOPBACK, which Bionic declares as an enum
      let flags = Int32(bitPattern: entry.pointee.ifa_flags), family = Int32(address.pointee.sa_family)
      guard flags & 0x40 != 0, flags & 0x8 == 0, family == AF_INET || family == AF_INET6
      else { continue }
      names.insert(String(cString: name))
    }
    return names
  }
  #endif

  #if os(Linux)
  /// The interface of the IPv4 default route (destination 00000000), else of an IPv6 one
  static func defaultRouteInterface() -> String? {
    if let routes = try? String(contentsOfFile: "/proc/net/route", encoding: .utf8) {
      for line in routes.split(separator: "\n").dropFirst() {
        let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
        if fields.count > 1, fields[1] == "00000000" { return String(fields[0]) }
      }
    }
    if let routes = try? String(contentsOfFile: "/proc/net/ipv6_route", encoding: .utf8) {
      for line in routes.split(separator: "\n") {
        let fields = line.split(separator: " ")
        if fields.count == 10, fields[0] == String(repeating: "0", count: 32), fields[1] == "00", fields[9] != "lo" {
          return String(fields[9])
        }
      }
    }
    return nil
  }
  #endif
}
