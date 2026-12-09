import UIKit

/// The grounds a screen is built on, lowest first: the iPad sidebar, then
/// the page beside it. Irisin's, so the two apps' columns match.
extension UIColor {
    /// The lowest ground in both modes: the iPad sidebar, with the detail
    /// column beside it (`.pageBackground`) a step brighter.
    static let panelBackground = UIColor { traits in
        guard traits.userInterfaceStyle == .dark else {
            return traits.accessibilityContrast == .high ? .systemGray5 : UIColor(hex: 0xF2F2F7)
        }
        return .black
    }

    /// Page background, a step above `.panelBackground` in both modes: in
    /// the dark, black on a page of its own and `elevatedGround` in the iPad
    /// detail column (`RootInterfaceController` elevates it) and in a sheet.
    static let pageBackground = ground(light: UIColor(hex: 0xFAFAFA))

    /// A page's ground one level up in the dark, well below the system's
    /// `#1C1C1E`: just off the black sidebar.
    private static let elevatedGround = UIColor(hex: 0x111111)

    /// `light` in light mode; in the dark, black at the base level and
    /// `elevatedGround` above it.
    private static func ground(light: UIColor) -> UIColor {
        UIColor { trait in
            guard trait.userInterfaceStyle == .dark else {
                return trait.accessibilityContrast == .high ? .white : light.resolvedColor(with: trait)
            }
            if trait.userInterfaceLevel == .elevated {
                return trait.accessibilityContrast == .high ? UIColor(hex: 0x1C1C1E) : elevatedGround
            }
            return .black
        }
    }
}

/// How thin a rule is: one physical pixel at the scale the view draws at.
/// Asked of the view and not the main screen, so a second window, an external
/// display or a capture at another scale keeps the hairline it should. A view
/// still being built has no scale yet — the current environment's, then 2,
/// stands in until it is in a hierarchy.
enum Hairline {
    /// One physical pixel where there is no view to ask.
    static var standard: CGFloat { 1 / scale(from: UITraitCollection.current.displayScale) }

    /// One physical pixel in `view`'s own environment.
    static func length(for view: UIView) -> CGFloat {
        1 / scale(from: view.traitCollection.displayScale)
    }

    private static func scale(from candidate: CGFloat) -> CGFloat {
        if candidate > 0 { return candidate }
        let current = UITraitCollection.current.displayScale
        return current > 0 ? current : 2
    }
}
