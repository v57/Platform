import SwiftUI

#if canImport(VisionKit) && os(iOS)
  import VisionKit
#elseif os(Android)
  import SwiftUIPortability
#endif

/// The system's document camera: it finds the page's edges, takes it when it holds still, straightens it, and lets
/// the user retake or add pages. VisionKit on iPhone and iPad; on Android the camera
/// app takes each page and `PageScanner` finds its edges, straightens it and shows it here; elsewhere `isAvailable` is false (the Mac takes pages
/// from an iPhone with Continuity Camera's Scan Documents instead, through SwiftUI's `importsItemProviders`).
///
/// ```swift
/// .sheet(isPresented: $scanning) {
///   DocumentCamera { pages in add(pages) } cancel: { scanning = false }.ignoresSafeArea()
/// }
/// ```
public struct DocumentCamera: View {
  /// The pages taken, as JPEG, in order.
  let finish: @MainActor ([PageImage]) -> Void
  let cancel: @MainActor () -> Void
  let quality: Double

  public init(
    quality: Double = 0.8, finish: @escaping @MainActor ([PageImage]) -> Void, cancel: @escaping @MainActor () -> Void
  ) {
    self.quality = quality
    self.finish = finish
    self.cancel = cancel
  }

  public static var isAvailable: Bool {
    #if canImport(VisionKit) && os(iOS)
      VNDocumentCameraViewController.isSupported
    #elseif os(Android)
      true
    #else
      false
    #endif
  }

  public var body: some View {
    #if canImport(VisionKit) && os(iOS)
      Camera(finish: finish, cancel: cancel, quality: quality)
    #elseif os(Android)
      PageCamera(finish: finish, cancel: cancel, quality: quality)
    #else
      Text("This device has no document camera.")
        .foregroundStyle(.secondary)
        .padding()
    #endif
  }
}

#if canImport(VisionKit) && os(iOS)
  private struct Camera: UIViewControllerRepresentable {
    let finish: @MainActor ([PageImage]) -> Void
    let cancel: @MainActor () -> Void
    let quality: Double

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
      let controller = VNDocumentCameraViewController()
      controller.delegate = context.coordinator
      return controller
    }

    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {
      context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor final class Coordinator: NSObject, @preconcurrency VNDocumentCameraViewControllerDelegate {
      var parent: Camera

      init(parent: Camera) { self.parent = parent }

      func documentCameraViewController(
        _ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan
      ) {
        let pages = (0..<scan.pageCount).compactMap { index -> PageImage? in
          let image = scan.imageOfPage(at: index)
          guard let cgImage = image.cgImage, let data = image.jpegData(compressionQuality: parent.quality) else {
            return nil
          }
          return PageImage(data: data, width: cgImage.width, height: cgImage.height)
        }
        parent.finish(pages)
      }

      func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { parent.cancel() }

      func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
        parent.cancel()
      }
    }
  }
#endif

#if os(Android)
  /// The pages taken so far, and the camera app for the next one, which opens at once for the first.
  private struct PageCamera: View {
    let finish: @MainActor ([PageImage]) -> Void
    let cancel: @MainActor () -> Void
    let quality: Double
    @State private var pages: [PageImage] = []
    @State private var isTaking = false
    @State private var hasStarted = false

    var body: some View {
      VStack(spacing: 16) {
        if pages.isEmpty {
          Spacer()
          if isTaking { ProgressView() } else { Text("Take a photo of each page.").foregroundStyle(.secondary) }
          Spacer()
        } else {
          ScrollView(.horizontal) {
            HStack(spacing: 12) {
              ForEach(pages.indices, id: \.self) { index in
                VStack(spacing: 8) {
                  Image(_platformData: pages[index].data)?.resizable().scaledToFit().frame(maxHeight: 420)
                  Button("Remove", role: .destructive) { pages.remove(at: index) }.disabled(isTaking)
                }
              }
            }
            .padding(.horizontal, 16)
          }
          .frame(maxHeight: .infinity)
        }
        HStack(spacing: 12) {
          Button("Cancel", role: .cancel) { cancel() }
          Spacer()
          Button(pages.isEmpty ? "Take Photo" : "Add Page") { take() }.disabled(isTaking)
          Button("Done") { finish(pages) }.disabled(pages.isEmpty || isTaking).keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
      }
      .padding(.vertical, 16)
      .frame(minWidth: 420, minHeight: 420)
      .onAppear {
        guard !hasStarted else { return }
        hasStarted = true
        take()
      }
    }

    private func take() {
      isTaking = true
      Task {
        let path = await AndroidServices.request("pick.camera")?.fields.first
        if let path, let photo = try? Data(contentsOf: URL(fileURLWithPath: path)) {
          try? FileManager.default.removeItem(atPath: path)
          let quality = quality
          let page = await Task.detached { () -> PageImage? in
            let quad = (try? await PageScanner.edges(in: photo)) ?? nil
            return try? PageScanner.straighten(photo, quad: quad ?? .full, quality: quality)
          }.value
          if let page { pages.append(page) }
        }
        isTaking = false
      }
    }
  }
#endif
