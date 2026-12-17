import ExactExtractStore
import SwiftUI
import UIKit

/// Turning a camera roll image into the two blobs the store keeps.
///
/// ### Why downscale at all
///
/// A modern iPhone photo is ~12 MP and several megabytes. The archive is a
/// single SQLite file the user is meant to be able to copy — `docs/08`'s "my
/// data is my data" only means something if the data is portable — and thirty
/// bags of coffee at 4 MB each would quietly turn a small, copyable file into
/// something that is not.
///
/// Nothing is lost by shrinking: this image exists to answer "which of these
/// three bags is it", from a 40pt row or a phone-width sheet. Neither needs
/// 12 MP.
enum BeanPhoto {

    /// Longest edge of the stored full-size image.
    ///
    /// Enough to read a roaster's label on a phone screen at full width, and
    /// about two orders of magnitude smaller than the original.
    static let photoMaxDimension: CGFloat = 1400

    /// Longest edge of the list thumbnail. Drawn at ~44pt, so this is generous
    /// even on a 3× display.
    static let thumbnailMaxDimension: CGFloat = 240

    static let photoQuality: CGFloat = 0.75
    static let thumbnailQuality: CGFloat = 0.7

    /// Both encodings of one picked image, or `nil` if it could not be encoded.
    ///
    /// Returned together because the store writes them together — a thumbnail
    /// without its photo is a state no reader should have to handle.
    static func encode(_ image: UIImage) -> (photo: [UInt8], thumbnail: [UInt8])? {
        guard
            let photo = jpeg(image, maxDimension: photoMaxDimension, quality: photoQuality),
            let thumbnail = jpeg(
                image, maxDimension: thumbnailMaxDimension, quality: thumbnailQuality)
        else { return nil }
        return (photo, thumbnail)
    }

    private static func jpeg(
        _ image: UIImage, maxDimension: CGFloat, quality: CGFloat
    ) -> [UInt8]? {
        let scaled = resized(image, maxDimension: maxDimension)
        guard let data = scaled.jpegData(compressionQuality: quality) else { return nil }
        return [UInt8](data)
    }

    /// Aspect-preserving resize. An image already smaller than `maxDimension`
    /// is returned untouched rather than upscaled — enlarging it would add
    /// bytes and no detail.
    private static func resized(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }

        let scale = maxDimension / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        // Render at 1× — `target` is already in the pixel budget we want, and
        // letting the renderer apply the screen scale would silently produce a
        // 2× or 3× larger image than asked for.
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// A bag's thumbnail, or a placeholder when there is none.
///
/// The placeholder is deliberately a real, sized tile rather than nothing: a
/// list where some rows have an image and others collapse is harder to scan
/// than one with a consistent left column, and scanning is the entire point.
struct BeanThumbnail: View {

    let thumbnail: [UInt8]?
    var size: CGFloat = 44

    var body: some View {
        Group {
            if let image = uiImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.12)
                    Image(systemName: "bag")
                        .font(.system(size: size * 0.4))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2))
        .accessibilityHidden(uiImage == nil)
    }

    private var uiImage: UIImage? {
        guard let thumbnail, !thumbnail.isEmpty else { return nil }
        return UIImage(data: Data(thumbnail))
    }
}

/// The system camera, as a SwiftUI sheet.
///
/// `PhotosPicker` covers the library but cannot take a new photo, and taking
/// one is the common case here — the bag is in your hand.
struct CameraPicker: UIViewControllerRepresentable {

    let onCapture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = .camera
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, dismiss: { dismiss() })
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate,
        UINavigationControllerDelegate
    {
        private let onCapture: (UIImage) -> Void
        private let dismiss: () -> Void

        init(onCapture: @escaping (UIImage) -> Void, dismiss: @escaping () -> Void) {
            self.onCapture = onCapture
            self.dismiss = dismiss
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage { onCapture(image) }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }

    /// `false` in the simulator and on a device with no usable camera, which is
    /// why the button that presents this is conditional rather than presenting
    /// a black screen.
    static var isAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }
}
