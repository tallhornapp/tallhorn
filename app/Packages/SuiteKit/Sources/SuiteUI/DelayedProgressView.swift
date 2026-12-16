import SwiftUI

/// A small spinner that appears only when loading takes longer than `delay` (300 ms by default), so fast loads
/// don't flash a spinner. The space is reserved from the start, so nothing moves when it appears.
public struct DelayedProgressView: View {
    private let label: String?
    private let delay: Duration
    @State private var isVisible = false

    /// - Parameter label: what's being waited for ("Preparing JSON…"), shown under the spinner; nil shows none.
    public init(_ label: String? = nil, delay: Duration = .milliseconds(300)) {
        self.label = label
        self.delay = delay
    }

    public var body: some View {
        Group {
            if let label {
                ProgressView { Text(label).foregroundStyle(.secondary) }
            } else {
                ProgressView()
            }
        }
        .controlSize(.small)
        .opacity(isVisible ? 1 : 0)
        .task {
            try? await Task.sleep(for: delay)
            isVisible = true
        }
    }
}
