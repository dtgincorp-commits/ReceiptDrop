import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import Vision

/// Full-screen viewer for the original captured receipt photo, reached by
/// tapping the thumbnail on the Bill Breakdown screen — lets the user check
/// the AI-read breakdown against the actual paper, pinch-zoomed for a closer
/// look, with two optional renderings one tap away: a contrast-boosted
/// "Enhanced" mode for faded thermal-paper text, and a "Cropped" mode that
/// deskews the receipt and removes the background (table, hand, etc.).
/// Neither is automatic — enhancement doesn't reliably help on every photo
/// (glare, very dark shots), and cropping only appears at all when detection
/// is confident (see `ReceiptCropService`) — so "Original" is always the
/// reliable fallback, one tap away.
struct BillPhotoViewerView: View {
    let photoData: Data
    let onDone: () -> Void

    private enum ViewMode: String, CaseIterable, Identifiable {
        case original = "Original"
        case enhanced = "Enhanced"
        case cropped = "Cropped"
        var id: String { rawValue }
    }

    @State private var viewMode: ViewMode = .original
    @State private var originalImage: UIImage?
    /// Where the receipt's corners are, found once on a small copy of the
    /// photo. nil = no confident crop, so the Cropped choice isn't offered.
    @State private var receiptCorners: VNRectangleObservation?
    /// Only the Enhanced *or* Cropped rendering is ever held, and only once
    /// the user picks it. This viewer used to build both, at full size, as
    /// soon as it opened: three full-resolution bitmaps (~150 MB for a
    /// 12 MP photo), enough to get the share extension killed.
    @State private var renderedMode: ViewMode?
    @State private var renderedImage: UIImage?
    @State private var renderTask: Task<Void, Never>?


    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image = currentImage {
                    ZoomableImageView(image: image)
                        .ignoresSafeArea()
                    if isRendering {
                        ProgressView().tint(.white)
                            .padding(12)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityLabel("Preparing \(viewMode.rawValue) view")
                    }
                } else {
                    // No adjacent text — this is the whole screen's content
                    // for the brief moment before the photo decodes.
                    ProgressView().tint(.white).accessibilityLabel("Loading photo")
                }
                VStack {
                    Spacer()
                    if availableModes.count > 1 {
                        Picker("View", selection: $viewMode) {
                            ForEach(availableModes) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(8)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 32)
                        .padding(.bottom, 24)
                    }
                }
            }
            .navigationTitle("Original Receipt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onDone)
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .task {
            let data = photoData
            let loaded = await Task.detached(priority: .userInitiated) { () -> (UIImage?, VNRectangleObservation?) in
                let original = AttachmentThumbnail.downsampled(from: data, maxPixelSize: ReceiptPhotoRendering.originalMaxPixels)
                let corners = AttachmentThumbnail.downsampled(from: data, maxPixelSize: ReceiptPhotoRendering.detectionMaxPixels)
                    .flatMap { ReceiptCropService.detectReceipt(in: $0) }
                return (original, corners)
            }.value
            originalImage = loaded.0
            receiptCorners = loaded.1
        }
        .onChange(of: viewMode) { mode in render(mode) }
        .onDisappear { renderTask?.cancel() }
    }

    /// Builds the rendering for `mode` off the main thread, replacing (not
    /// adding to) whichever one was held before. Back on Original, the
    /// rendering is let go entirely.
    private func render(_ mode: ViewMode) {
        renderTask?.cancel()
        guard mode != .original else {
            renderedMode = nil
            renderedImage = nil
            return
        }
        guard renderedMode != mode else { return }
        renderedMode = nil
        renderedImage = nil
        let data = photoData
        let corners = receiptCorners
        renderTask = Task {
            let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let working = AttachmentThumbnail.downsampled(from: data, maxPixelSize: ReceiptPhotoRendering.renderingMaxPixels) else { return nil }
                switch mode {
                case .enhanced: return ReceiptPhotoRendering.enhance(working)
                case .cropped: return corners.flatMap { ReceiptCropService.apply($0, to: working) }
                case .original: return nil
                }
            }.value
            guard !Task.isCancelled, viewMode == mode else { return }
            renderedMode = mode
            renderedImage = image
        }
    }

    /// Picked Enhanced or Cropped, and its rendering isn't ready yet.
    private var isRendering: Bool {
        viewMode != .original && renderedMode != viewMode
    }

    private var availableModes: [ViewMode] {
        guard originalImage != nil else { return [.original] }
        var modes: [ViewMode] = [.original, .enhanced]
        if receiptCorners != nil { modes.append(.cropped) }
        return modes
    }

    /// The original stands in while a rendering is being made, or if one
    /// couldn't be made.
    private var currentImage: UIImage? {
        if viewMode != .original, renderedMode == viewMode, let renderedImage { return renderedImage }
        return originalImage
    }
}

/// The image work behind `BillPhotoViewerView`, kept out of the view so it
/// can run off the main thread (and be tested) without touching view state.
enum ReceiptPhotoRendering {
    /// The zoomable original. Saved photos are already at most 4096 px
    /// (`SubmitImageEncoder`), so this only shrinks a huge photo still
    /// waiting to be saved — e.g. a 48 MP shot shared from Photos.
    static let originalMaxPixels: CGFloat = 4096
    /// Enhanced and Cropped are made from a copy this size: still sharper
    /// than any iPhone screen, at about half the memory of a 12 MP bitmap.
    static let renderingMaxPixels: CGFloat = 3000
    /// Receipt-edge detection works on a smaller copy; the corners it finds
    /// are fractions of the image, so they apply to the larger copy too.
    /// 2048, not smaller: on 125 real receipt photos, 2048 found exactly the
    /// same corners as the full photo, while 1024 mis-cropped one of them.
    static let detectionMaxPixels: CGFloat = 2048
    private static let context = CIContext()

    /// Boosts contrast and desaturates toward a crisper black-on-white
    /// "scanned document" look — helps faded thermal-paper text pop on many
    /// photos, though not a guaranteed improvement on every one.
    static func enhance(_ image: UIImage) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        // `CIImage(image:)` doesn't reliably apply the source UIImage's
        // orientation, so a photo taken in portrait can come back rotated
        // after the round-trip through Core Image — explicitly bake in the
        // correct orientation ourselves before filtering.
        let ciImage = CIImage(cgImage: cgImage).oriented(cgOrientation(from: image.imageOrientation))
        let filter = CIFilter.colorControls()
        filter.inputImage = ciImage
        filter.contrast = 1.4
        filter.brightness = 0.05
        filter.saturation = 0.0
        guard let output = filter.outputImage,
              let outputCG = context.createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: outputCG, scale: image.scale, orientation: .up)
    }

    private static func cgOrientation(from orientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}

/// A `UIScrollView`-backed image view for reliable pinch-to-zoom and pan —
/// SwiftUI's native gesture modifiers are fussier to get right for this than
/// the well-worn UIKit pattern (same approach Photos-style viewers use).
///
/// Not private to this file: shared by more than one viewer — this bill
/// photo viewer and Edit Receipt's preview for a not-yet-saved attachment
/// (see `ImageQuickPreview` in `EditReceiptView.swift`). Check both call
/// sites before changing its zoom limits or layout.
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])
        context.coordinator.imageView = imageView
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var imageView: UIImageView?
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    }
}
