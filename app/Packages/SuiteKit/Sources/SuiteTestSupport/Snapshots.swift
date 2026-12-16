import AppKit
import SnapshotTesting
import SwiftUI
import Testing

/// Appearances every visual component is snapshotted in.
public enum SnapshotAppearance: String, CaseIterable, Sendable {
    case light, dark

    public var nsAppearance: NSAppearance? {
        switch self {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Hosts a SwiftUI view at a fixed size and appearance, ready for `assertSnapshot(of:as: .image)`.
///
/// Limitation: Liquid Glass (`glassEffect`, `.glass` button styles) is composited by the window
/// server and renders blank in offscreen snapshots. Snapshot the material fallback instead and
/// verify glass visually with the `manual-qa` skill.
@MainActor
public func snapshotHost(
    _ view: some View,
    size: CGSize,
    appearance: SnapshotAppearance
) -> NSView {
    let host = NSHostingView(
        rootView:
            view
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
    )
    host.frame = CGRect(origin: .zero, size: size)
    // Lists, ContentUnavailableView and other AppKit-backed SwiftUI views only draw inside a window,
    // so host the view in a real (never shown) window and let the run loop settle once.
    let window = SnapshotWindow(
        contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = appearance.nsAppearance
    window.contentView = host
    host.appearance = appearance.nsAppearance
    window.layoutIfNeeded()
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    host.layoutSubtreeIfNeeded()
    flattenSelectionMaterials(in: host)
    snapshotWindows.append(window)  // keep alive for the duration of the test process
    return host
}

@MainActor private var snapshotWindows: [NSWindow] = []

/// Puts a flat fill in place of each selected sidebar row's background: macOS 27 draws that with a material only the
/// window server renders, so captured off screen it's a black box that hides the row.
@MainActor
private func flattenSelectionMaterials(in view: NSView) {
    for child in view.subviews {
        if let material = child as? NSVisualEffectView, material.material == .selection {
            view.addSubview(SelectionFill(replacing: material), positioned: .above, relativeTo: material)
            material.isHidden = true
        }
        flattenSelectionMaterials(in: child)
    }
}

private final class SelectionFill: NSView {
    private let color: NSColor

    init(replacing material: NSVisualEffectView) {
        color = material.isEmphasized ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
        super.init(frame: material.frame)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}

/// Renders the same on every Mac, whatever its screen, so references recorded on one Mac match another: 1x (at a Retina Mac's 2x every snapshot would be twice the size) in sRGB (a Display P3 screen
/// shifts saturated colours by a few levels).
private final class SnapshotWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 1 }
    override var colorSpace: NSColorSpace? {
        get { .sRGB }
        set {}
    }
}

/// How many hosts `assertHostedSnapshot` tries before a mismatch fails.
public let hostedSnapshotAttempts = 4

/// The pause, in seconds, before each further host.
let hostedSnapshotPauses: [TimeInterval] = [0.2, 0.5, 1]

/// Snapshot recording is opt-in (`SNAPSHOT_RECORD=1`, or `app/scripts/test.sh snapshots` for all of them).
/// Locally, missing references are recorded so a new test can be committed.
public var snapshotRecordMode: SnapshotTestingConfiguration.Record {
    ProcessInfo.processInfo.environment["SNAPSHOT_RECORD"] == "1" ? .all : .missing
}

/// Asserts a SwiftUI view, hosted by `snapshotHost`, against its reference image. A mismatch is checked again against
/// a freshly hosted view, up to `hostedSnapshotAttempts` hosts in all, before it fails: under a fully parallel run on a
/// loaded machine, AppKit now and then lays out a text field with the wrong font metrics (a 1–2 pt shift in an
/// otherwise identical image), sometimes several times in a row, and a later host renders it right. Passing snapshots do no
/// extra work, and a missing or newly recorded reference is never retried.
@MainActor
public func assertHostedSnapshot<V: View>(
    of view: @autoclosure () -> V, size: CGSize, appearance: SnapshotAppearance,
    as snapshotting: Snapshotting<NSView, NSImage>, named name: String,
    record: SnapshotTestingConfiguration.Record = snapshotRecordMode,
    fileID: StaticString = #fileID, filePath: StaticString = #filePath, testName: String = #function,
    line: UInt = #line, column: UInt = #column
) {
    var failure: String?
    for attempt in 1...hostedSnapshotAttempts {
        failure = verifySnapshot(
            of: snapshotHost(view(), size: size, appearance: appearance), as: snapshotting, named: name,
            record: record, fileID: fileID, file: filePath, testName: testName, line: line, column: column)
        guard let message = failure, attempt < hostedSnapshotAttempts, message.contains("does not match reference")
        else { break }
        // Only after a mismatch, so passing snapshots never hold the main thread longer than `snapshotHost`'s turn. The
        // pauses grow: on a loaded machine the wrong metrics can last for a few hosts in a row.
        RunLoop.current.run(until: Date().addingTimeInterval(hostedSnapshotPauses[attempt - 1]))
    }
    if let failure {
        Issue.record(
            Comment(rawValue: failure),
            sourceLocation: SourceLocation(
                fileID: fileID.description, filePath: filePath.description, line: Int(line), column: Int(column)))
    }
}
