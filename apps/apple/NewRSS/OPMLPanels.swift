import ReaderCore
import SwiftUI
import UniformTypeIdentifiers

extension View {
  /// The file panels that import and export the subscriptions, and what came of
  /// them. A sheet needs its own: the view under it cannot show any meanwhile.
  func opmlPanels(importing: Binding<Bool>, exporting: Binding<Bool>) -> some View {
    modifier(OPMLPanels(importing: importing, exporting: exporting))
  }
}

private struct OPMLPanels: ViewModifier {
  @Environment(ReaderStore.self) private var store
  @Environment(\.locale) private var locale
  @Binding var importing: Bool
  @Binding var exporting: Bool

  @State private var notice: String?

  func body(content: Content) -> some View {
    content
      #if os(iOS)
        .sheet(isPresented: $importing) {
          OPMLPicker { importOPML(.success($0)) }.ignoresSafeArea()
        }
      #else
        .fileImporter(isPresented: $importing, allowedContentTypes: [.opml, .xml]) { result in
          importOPML(result)
        }
      #endif
      .fileExporter(
        isPresented: $exporting, document: OPMLDocument(data: store.exportOPML()), contentType: .opml,
        defaultFilename: "NewRSS"
      ) { result in
        if case .failure(let error) = result { notice = store.localizedDescription(for: error) }
      }
      .alert(notice ?? "", isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
        Button("好") {}
      }
  }

  private func importOPML(_ result: Result<URL, any Error>) {
    do {
      let url = try result.get()
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      let data = try Data(contentsOf: url)
      Task {
        do {
          let added = try await store.importOPML(data)
          notice = added == 0
            ? AppStrings.string("没有新的订阅", locale: locale)
            : AppStrings.string("已导入 \(added) 个订阅", locale: locale)
          if added > 0 {
            await store.refreshAll()
          }
        } catch {
          notice = store.localizedDescription(for: error)
        }
      }
    } catch {
      notice = store.localizedDescription(for: error)
    }
  }
}

#if os(iOS)
  /// Asks for a copy of the file, which `fileImporter` cannot. Opened in place, a file never reaches
  /// an app that is signed with an app ID other than its bundle ID: the panel just stays open.
  private struct OPMLPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.opml, .xml], asCopy: true)
      picker.delegate = context.coordinator
      return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
      let onPick: (URL) -> Void

      init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

      // Called once the panel is gone, so an alert can show right away.
      func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let url = urls.first { onPick(url) }
      }
    }
  }
#endif

extension UTType {
  /// Declared in Info.plist: the system does not know OPML files by itself, and
  /// the file panel of a phone then lets none be chosen.
  static let opml = UTType(importedAs: "org.opml.opml", conformingTo: .xml)
}

struct OPMLDocument: FileDocument {
  static let readableContentTypes: [UTType] = [.opml]
  var data: Data

  init(data: Data) {
    self.data = data
  }

  init(configuration: ReadConfiguration) throws {
    data = configuration.file.regularFileContents ?? Data()
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}
