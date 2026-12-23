#if os(Android)
  import Foundation
  import SwiftUI

  /// Android's own WebView (through SwiftUI's `AndroidWebPage`) behind `PlatformWebPage`. A script that throws gives nil:
  /// Android doesn't tell it from one without a value.
  @MainActor
  final class WebEngine {
    weak var page: PlatformWebPage?
    let web = AndroidWebPage()

    init() {
      web.onState = { [weak self] in self?.update($0) }
      web.onFailure = { [weak self] in self?.page?.errorMessage = $0 }
      web.decide = { [weak self] url, isMainFrame, isLink in
        let navigation = PlatformWebNavigation(url: URL(string: url), isMainFrame: isMainFrame, isLinkActivated: isLink)
        return self?.page?.decide(navigation) != .cancel
      }
      web.onMessage = { [weak self] in self?.receive($1, from: $0) }
    }

    // MARK: Bridge

    /// Only the script put into the main frame knows it.
    private let secret = UUID().uuidString

    private static func origin(_ url: URL?) -> String? {
      guard let url, let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
      let usual = scheme == "https" ? 443 : 80
      return "\(scheme)://\(host)" + (url.port.map { $0 == usual ? "" : ":\($0)" } ?? "")
    }

    /// Puts the bridge into the document, once: it runs each time the page reports something, as there's no telling when
    /// the new document took the old one's place.
    private func installBridge() {
      guard let bridge = page?.bridge, let origin = Self.origin(bridge.origin) else { return }
      web.evaluate("""
        (() => {
          if (location.origin !== "\(origin)" || window.__v57Reply) return
          const calls = new Map()
          let last = 0
          const ask = window.prompt.bind(window)
          Object.defineProperty(window, "__v57Reply", { value: (id, value, error) => {
            const call = calls.get(id)
            calls.delete(id)
            if (call) error === null ? call.resolve(value) : call.reject(new Error(error))
          } })
          const post = value => new Promise((resolve, reject) => {
            calls.set(++last, { resolve, reject })
            ask("dev.v57.bridge", JSON.stringify(["\(secret)", last, JSON.stringify(value === undefined ? null : value)]))
          })
          \(bridge.script)
        })()
        """) { _ in }
    }

    private func receive(_ message: String, from address: String) {
      struct Call: Decodable {
        var secret: String, id: Int, value: String
        init(from decoder: any Decoder) throws {
          var values = try decoder.unkeyedContainer()
          secret = try values.decode(String.self)
          id = try values.decode(Int.self)
          value = try values.decode(String.self)
        }
      }
      guard let bridge = page?.bridge, let call = try? JSONDecoder().decode(Call.self, from: Data(message.utf8)),
        call.secret == secret, let origin = Self.origin(URL(string: address)), origin == Self.origin(bridge.origin)
      else { return }
      Task { @MainActor [weak self] in
        let reply: String
        do { reply = "\(try await bridge.answer(call.value)), null" } catch {
          let text = (try? JSONEncoder().encode(String(describing: error))).map { String(decoding: $0, as: UTF8.self) } ?? "\"Failed\""
          reply = "null, \(text)"
        }
        // The page may have moved on to another site meanwhile.
        self?.web.evaluate("if (location.origin === \"\(origin)\" && window.__v57Reply) window.__v57Reply(\(call.id), \(reply))") { _ in }
      }
    }

    private func update(_ state: AndroidWebPage.State) {
      guard let page else { return }
      installBridge()
      let url = URL(string: state.url)
      if page.title != state.title { page.title = state.title }
      if page.url != url { page.url = url }
      if page.isLoading != state.isLoading { page.isLoading = state.isLoading }
      if page.estimatedProgress != state.progress { page.estimatedProgress = state.progress }
      if page.canGoBack != state.canGoBack { page.canGoBack = state.canGoBack }
      if page.canGoForward != state.canGoForward { page.canGoForward = state.canGoForward }
    }

    func load(_ url: URL) {
      guard web.isAvailable else {
        page?.url = url
        page?.errorMessage = "This device has no web view: Android System WebView is switched off."
        return
      }
      web.load(url)
    }

    func load(html: String, baseURL: URL?) { web.load(html: html, baseURL: baseURL) }
    func reload() {
      page?.errorMessage = nil
      web.reload()
    }
    func stopLoading() { web.stopLoading() }
    func goBack() { web.goBack() }
    func goForward() { web.goForward() }

    func evaluateJavaScript(_ script: String, completion: @escaping @MainActor (Result<String?, PlatformWebError>) -> Void) {
      guard web.isAvailable else { return completion(.failure(PlatformWebError("No web engine on this device"))) }
      web.evaluate(script) { completion(.success(Self.text(ofJSON: $0))) }
    }

    /// A string as it is, anything else as its JSON.
    private static func text(ofJSON json: String) -> String? {
      if json == "null" { return nil }
      guard json.hasPrefix("\"") else { return json }
      return try? JSONDecoder().decode(String.self, from: Data(json.utf8))
    }
  }
#endif
