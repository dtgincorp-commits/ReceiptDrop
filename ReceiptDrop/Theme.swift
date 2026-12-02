import SwiftUI

/// Shared accent color for a brighter, more distinct look.
enum Theme {
    static let skyBlue = Color(red: 0.29, green: 0.69, blue: 0.96)
    static let skyBlueLight = Color(red: 0.85, green: 0.94, blue: 1.0)
    /// A more vivid, saturated blue for small high-contrast accents like badges.
    static let skyBlueBright = Color(red: 0.20, green: 0.72, blue: 1.0)
    /// iOS system blue (#0A84FF) — reserved for the one primary action on a
    /// screen (the floating "New Receipt" button), so it reads as *the* thing
    /// to tap rather than blending into the sky-blue used for ordinary accents.
    static let actionBlue = Color(red: 0.039, green: 0.518, blue: 1.0)
    /// Marks receipts dated on a Saturday or Sunday (the SAT/SUN badge and
    /// the row tint) — teal because no other row state uses it.
    static let weekend = Color.teal
    /// The Look Again swipe: a deep lagoon teal, darker and greener than
    /// `skyBlue` (Edit, beside it) and `weekend`, so the three never blur.
    static let lookAgain = Color(red: 0.0, green: 0.52, blue: 0.56)
    /// The user's own note on a receipt: a warm amber-to-coral "sunset"
    /// gradient, used for the faint fill behind the note (its quote mark is
    /// `weekend`, its border `skyBlueBright`).
    /// Warm, but pinker than the review orange so the two don't blur, and
    /// unlike plain yellow it doesn't go muddy olive at low opacity in dark
    /// mode.
    static let noteGradient = LinearGradient(
        colors: [Color(red: 1.0, green: 0.70, blue: 0.28), Color(red: 1.0, green: 0.42, blue: 0.54)],
        startPoint: .leading, endPoint: .trailing)
}
