#if os(Android)
  import Foundation
  import SwiftUIPortability

  /// Android's NsdManager behind the browser, through v57/SwiftUI's host (`AndroidDevice.browseServices`). It names no
  /// host, so `hostName` is the first address.
  final class BrowserBackend: @unchecked Sendable {
    private let lock = NSLock()
    private var browser: Int32?

    func start(type: String, domain: String?, peerToPeer: Bool, onChange: @escaping @Sendable ([DiscoveredService]) -> Void) {
      stop()
      let started = AndroidDevice.browseServices(type: type) { found in
        var table = ServiceTable()
        for service in found where !service.addresses.isEmpty {
          let instance = ServiceTable.Instance(name: service.name, type: type, domain: "local", interface: 0, proto: 0)
          table.resolved[instance] = DiscoveredService(
            name: service.name, type: type, domain: "local", hostName: service.addresses[0], port: service.port,
            addresses: service.addresses, txt: service.txt)
        }
        onChange(table.services)
      }
      lock.withLock { browser = started }
      if started == nil { onChange([]) }
    }

    func stop() {
      let running = lock.withLock {
        defer { browser = nil }
        return browser
      }
      if let running { AndroidDevice.stopBrowsing(running) }
    }
  }

  /// Nothing is advertised yet: no app of ours is a host on Android.
  final class AdvertiserBackend: @unchecked Sendable {
    func start(
      name: String, type: String, port: UInt16, txt: [String: String],
      onEvent: @escaping @Sendable (ServiceAdvertiserEvent) -> Void
    ) { onEvent(.failed("No DNS-SD advertising on Android yet")) }
    func stop() {}
  }
#endif
