import SwiftUI
import UIKit

/// A small pill with a minus inside: "listed, but not counted in the
/// total". Drawn, because SF Symbols has `plus.capsule` but no minus
/// version — and a pill-shaped mark reads as "this pill is switched off"
/// next to the category pills. Scales with the text it sits beside.
struct LeftOutMark: View {
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 10

    var body: some View {
        ZStack {
            Capsule().strokeBorder(lineWidth: max(1.2, height * 0.13))
            Capsule().frame(width: height * 0.75, height: max(1.4, height * 0.16))
        }
        .frame(width: height * 1.7, height: height)
        .accessibilityHidden(true)
    }

    /// The same mark as a template image, for menus and pickers, which only
    /// take images. Tinted like a system symbol.
    @MainActor static let templateImage: UIImage = {
        let renderer = ImageRenderer(content: ZStack {
            Capsule().strokeBorder(lineWidth: 1.6)
            Capsule().frame(width: 9, height: 1.8)
        }
        .frame(width: 20, height: 12)
        .foregroundStyle(.black))
        renderer.scale = 3
        return (renderer.uiImage ?? UIImage()).withRenderingMode(.alwaysTemplate)
    }()
}

extension CategoryStore.AllViewMode {
    /// For tight rows; the menu itself uses `title`.
    var shortTitle: String {
        switch self {
        case .showAndCount: return "Count"
        case .showOnly: return "Don't Count"
        case .hide: return "Hidden"
        }
    }

    /// The mark for this setting, for menus and pickers.
    @MainActor var image: Image {
        self == .showOnly ? Image(uiImage: LeftOutMark.templateImage) : Image(systemName: systemImage)
    }

    /// The mark for this setting beside text (pills, the total's note).
    @MainActor @ViewBuilder var mark: some View {
        if self == .showOnly {
            LeftOutMark()
        } else {
            Image(systemName: systemImage)
        }
    }
}
