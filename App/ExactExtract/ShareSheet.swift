import SwiftUI

/// Wraps `UIActivityViewController`, which has no SwiftUI equivalent that can
/// share an arbitrary file URL.
///
/// Lifted out of `HistoryView` when the curve editor needed the same thing
///. `ShareLink` is not a substitute here: it wants its item at render
/// time, and both call sites write the file only once the user has asked for it.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// A file that has been written and is ready to hand to the share sheet.
struct ExportedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}
