import AppKit
import SnapshotTesting
import SuiteTestSupport
import SwiftUI
import Testing

/// Counts how many times a view was hosted, so the first host can render differently from the next.
@MainActor
private final class Hosts {
    var count = 0

    func next(_ first: String, then later: String) -> some View {
        count += 1
        return Text(count == 1 ? first : later).font(.system(size: 24)).padding()
    }
}

private let size = CGSize(width: 120, height: 60)

@MainActor
@Test("a mismatch is checked again against fresh hosts before it fails", .tags(.snapshot))
func hostedSnapshotRetriesAMismatch() {
    // The reference shows "B".
    assertHostedSnapshot(
        of: Text("B").font(.system(size: 24)).padding(), size: size, appearance: .light,
        as: .image(precision: 1, perceptualPrecision: 1), named: "reference")

    // The first host draws "A" (a transient mismatch), the second draws "B": the snapshot passes.
    let hosts = Hosts()
    assertHostedSnapshot(
        of: hosts.next("A", then: "B"), size: size, appearance: .light,
        as: .image(precision: 1, perceptualPrecision: 1), named: "reference")
    #expect(hosts.count == 2)

    // A view that never matches is still a failure, after every attempt.
    let wrong = Hosts()
    withKnownIssue {
        assertHostedSnapshot(
            of: wrong.next("C", then: "C"), size: size, appearance: .light,
            as: .image(precision: 1, perceptualPrecision: 1), named: "reference")
    }
    #expect(wrong.count == hostedSnapshotAttempts)

    // A matching first host isn't hosted again.
    let matching = Hosts()
    assertHostedSnapshot(
        of: matching.next("B", then: "X"), size: size, appearance: .light,
        as: .image(precision: 1, perceptualPrecision: 1), named: "reference")
    #expect(matching.count == 1)
}
