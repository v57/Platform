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
    }

    private func update(_ state: AndroidWebPage.State) {
      guard let page else { return }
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
