import SwiftUI

/// The default Roamorrow palette follows the system light or dark appearance.
public struct SystemTheme: Theme {
    public let name = "System"
    public var background: Color { CompanionHomeStyle.paper }
    public var surface: Color { CompanionHomeStyle.desktopComposerSurface }
    public var accent: Color { CompanionHomeStyle.accent }
    public var secondary: Color { CompanionHomeStyle.seal }
    public var primaryText: Color { CompanionHomeStyle.ink }
    public var secondaryText: Color { CompanionHomeStyle.secondaryInk }

    public init() {}
}
