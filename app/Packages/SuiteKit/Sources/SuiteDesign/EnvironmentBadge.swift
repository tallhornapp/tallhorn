import SwiftUI

/// The environment a connection points at. Shown only as a thin window bar and a small badge —
/// never as a flooded surface.
public enum DeploymentEnvironment: String, CaseIterable, Sendable, Codable {
    case none, development, staging, production

    public var label: String? {
        switch self {
        case .none: nil
        case .development: String(localized: "suite.environmentBadge.development", defaultValue: "Development")
        case .staging: String(localized: "suite.environmentBadge.staging", defaultValue: "Staging")
        case .production: String(localized: "suite.environmentBadge.production", defaultValue: "Production")
        }
    }

    /// The compact badge's letter. English in every language by design: "dev", "staging" and "prod" are developers'
    /// shorthand everywhere, and the first letters of the localized words clash ("P" for both Development and
    /// Production in Polish). The badge's tooltip and VoiceOver label give the localized word.
    public var initial: String? {
        switch self {
        case .none: nil
        case .development: "D"
        case .staging: "S"
        case .production: "P"
        }
    }

    public var tint: Color? {
        switch self {
        case .none: nil
        case .development: .green
        case .staging: .orange
        case .production: .red
        }
    }
}

/// A compact capsule badge, e.g. "PRODUCTION" next to a connection name. Pairs color with text.
public struct EnvironmentBadge: View {
    public let environment: DeploymentEnvironment
    /// Only the environment's letter (`initial`), for rows too narrow for the whole word; the localized word is in the
    /// tooltip and the accessibility label. The badge itself is never cut off.
    public var isCompact: Bool

    public init(_ environment: DeploymentEnvironment, compact: Bool = false) {
        self.environment = environment
        self.isCompact = compact
    }

    public var body: some View {
        if let label = environment.label, let tint = environment.tint, let initial = environment.initial {
            let badge = (isCompact ? Text(verbatim: initial) : Text(label.uppercased()))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, isCompact ? Spacing.xs : Spacing.xs + 2)
                .padding(.vertical, Spacing.xxs)
                .background(tint.opacity(0.15), in: .capsule)
                .accessibilityLabel(
                    String(localized: "suite.environmentBadge.environment", defaultValue: "Environment: \(label)"))
            if isCompact { badge.help(label) } else { badge }
        }
    }
}
